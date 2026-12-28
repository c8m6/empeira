# frozen_string_literal: true

module Empeira
  module ControlPlane
    # Dependency ordering belongs to the control-plane resource; native mutations
    # use infrastructure phases and inventory publication uses brief transactions.
    # rubocop:disable-next Metrics/ClassLength
    class Controller
      def initialize(context:, runtime:, store:, runner: Execution::Runner.new, plan: nil, progress: Progress.new)
        @progress = progress
        @runner = runner
        @context = context
        @runtime = runtime
        @store = store
        @plan = plan || Plan.new(context: context)
        @health = Health.new(runtime: runtime, plan: @plan, guard: -> { @store.operation&.check! })
        logger = @runner.method(:debug) if @runner.respond_to?(:debug)
        @direct_resolver = Network::DirectEgress::Resolver.new(logger: logger)
        @observed = {}
      end

      # rubocop:disable-next Metrics/AbcSize, Metrics/MethodLength -- Dependency-ordered reconciliation shares one transaction.
      def up
        preflight unless @desired_images
        critical do
          load_state
          check_network_architecture!
          check_service_names!
          @gateway_reconciling = true
          capture_services
          lockdown_existing_gateway
          prepare_files
          @progress.stage(20, 'Preparing persistent storage...')
          prepare_storage
          prepare_network_services
          @plan.environment.prepare
        end
        @progress.stage(45, 'Starting PostgreSQL...')
        critical { reconcile('postgres') } if @plan.database?
        @progress.stage(60, 'Starting configuration server...')
        critical { reconcile('server') }
        prepare_postgres
        prepare_server
        prepare_puppetdb
        @plan.additional_services.each_key { |key| critical { reconcile(key) } }
        critical do
          activate_dns
          prepare_browser
          refresh_redirects
        end
        @progress.stage(95, 'Verifying control plane...')
        finish_reconciliation
        @changed
      rescue StandardError
        critical { lockdown_existing_gateway } if @gateway_reconciling
        raise
      ensure
        @desired_images = nil
        @service_snapshot = nil
        @discovery_nodes = nil
        @gateway_locked_id = nil
        @gateway_reconciling = false
      end

      # The browser lifecycle may change only the browser pair. Required workspace
      # services and networks are inspected without being started or reconciled.
      # rubocop:disable-next Metrics/MethodLength -- Validate shared service ownership before the serialized browser resource reconciliation.
      def browser
        load_state
        require_initialized_browser_workspace!
        @plan.browser_enabled = true
        check_service_names!
        require_browser_access_network!
        @dns = require_running_service!('dns')
        definitions = Browser.new(@plan).definitions(dns: @dns)
        check_images(definitions: definitions)
        critical do
          reconcile_browser('browser', definitions.fetch('browser'))
          record_browser_address
          reconcile_browser('browser-ui', definitions.fetch('browser-ui'))
        end
        browser_url
      ensure
        @desired_images = nil
      end

      def prepare_network_services
        @progress.stage(30, 'Starting CoreDNS and gateways...')
        ensure_egress
        reconcile_bridge('apply')
        reconcile_gateway
        protect_existing_nodes
        reconcile('dns')
        @dns = @observed.fetch('dns').dig('networks', @plan.network, 'IPAddress')
        raise Error, 'DNS service has no address in the isolated network' if @dns.nil? || @dns.empty?

        @proxy_configuration_changed = @plan.files.bind_dns(@dns)
        reconcile_proxy
      end

      def reconcile_bridge(action)
        definition = Network::Definition.new(workspace: @context.workspace, policy: Network::Policy.new)
        definition.allocation = @plan.subnet
        if action == 'apply'
          @inventory['bridge_prepared'] = true
          @inventory['bridge_image'] = @plan.gateway_artifact.fetch(:image)
          save
        end
        network_id = @state.dig('resources', 'network', 'id')
        @runtime.reconcile_workspace_bridge(definition: definition, expected_id: network_id,
                                            image: @inventory.fetch('bridge_image'), action: action)
      end

      def remove_workspace_bridge
        reconcile_bridge('remove') if @inventory['bridge_prepared']
        @inventory.delete('bridge_prepared')
        @inventory.delete('bridge_image')
      end

      def protect_existing_nodes
        return if @state.fetch('nodes', {}).empty?

        definition = @plan.definitions.fetch('dns')
        resource = service_resource(definition, expected_id: recorded('dns'))
        return if resource && !stale?('dns', resource, definition)

        raise Error, 'DNS replacement would invalidate existing node resolver bindings; destroy nodes before empeira up'
      end

      # rubocop:disable-next Metrics/AbcSize -- Quiesce creation before removing the dependent control-plane resources and retained state.
      def down
        load_state
        @progress.stage(25, 'Removing service containers...')
        (@inventory.fetch('services').keys - %w[dns proxy gateway]).reverse_each { |key| critical { remove(key) } }
        %w[proxy dns gateway].each { |key| critical { remove(key) } }
        critical do
          remove_workspace_bridge
          remove_egress
          @inventory['stopped'] = true
          save if @state['control_plane']
        end
        @changed
      end

      def destroy
        down
        @progress.stage(75, 'Removing persistent volumes and credentials...')
        @inventory.fetch('volumes').each_key do |key|
          @runtime.remove_volume(identity(key), expected_id: @inventory.fetch('volumes').fetch(key).fetch('id'))
          @inventory.fetch('volumes').delete(key)
          save
        end
        cleanup_files
      end

      def status(state: @store.load, verify: false)
        load_state(state)
        definitions = service_keys.to_h { |key| [key, identity(key)] }
        expected = @inventory.fetch('services').transform_values { |record| record['id'] }
        @observed = @runtime.inspect_services(definitions, expected_ids: expected)
        report = @observed.to_h { |key, resource| [key.capitalize, readiness(key, resource)] }
        report.merge(summary(report, verify: verify))
      end

      def browser_url
        Browser.url(@observed.fetch('browser-ui'))
      end

      def preflight
        validate
        critical { lockdown_existing_gateway }
        check_images
      end

      def validate
        load_state
        capture_dns_definition
        @plan.validate_server_mounts!
        check_network_architecture!
        check_service_names!
        @plan.validate_dns_rewrites!
        @plan.validate_network_redirects!
        validate_redirect_routes!
        @plan.module_request.warnings.each { |message| @progress.warning(message) }
        @plan.module_request.verify_available!
      end

      private

      def critical(&)
        if @store.operation
          @store.operation.resource('infrastructure-phase', &)
        else
          yield
        end
      end

      def capture_dns_definition
        @plan.additional_resolver_key
        @previous_dns_options = @state.dig('definition', 'components', 'dns')&.except('environment')
      end

      def validate_redirect_routes!
        entries = @plan.config.dig('network', 'redirects')
        unless entries.any? { |entry| Network::DirectEgress::BENCHMARK.include?(entry.fetch('from').fetch('ip')) }
          return
        end

        routes = Platform::Routes.new(platform: @context.platform, runner: @runner).ipv4 + @runtime.network_subnets
        Network::Redirects.validate_routes!(entries, routes: routes)
      end

      def cleanup_files
        @plan.files.cleanup
        Server::RelayCertificate.new(context: @context).cleanup
        @plan.environment.cleanup
        @plan.additional_configurations.cleanup
      end

      def prepare_browser
        return unless @plan.browser_enabled

        reconcile('browser')
        record_browser_address
        reconcile('browser-ui')
      end

      def check_service_names!
        names = @state.fetch('nodes', {}).keys.map { |name| name.delete_suffix('.empeira.internal') }
        return unless names.intersect?(@plan.definitions.keys)

        raise Error, 'Additional service name collides with an existing node; rename the service or destroy that node'
      end

      def prepare_files
        @plan.additional_configurations.prepare
        @plan.module_request
        prepare_dns_resolution
        @direct_egress = resolve_direct_egress
        prepare_service_configuration
        prepare_gateway_plan
      end

      def prepare_service_configuration
        definition = @plan.definitions.fetch('dns')
        resource = service_resource(definition, expected_id: recorded('dns'))
        record_dns_definition(resource, definition) if resource && !definition_changed?('dns', resource, definition)
        @plan.files.prepare(**@dns_resolution, bootstrap: true,
                                               preserve_corefile: resource&.fetch('state') == 'running')
      end

      def prepare_dns_resolution
        resolver = Platform::Resolvers.new(platform: @context.platform, runner: @runner)
        upstreams = resolver.resolve(@plan.config.fetch('dns').fetch('upstream'))
        @dns_resolution = { upstreams: upstreams, routes: resolver.routes }
      end

      def prepare_gateway_plan
        @plan.validate_network_redirects!
        @gateway_plan = Network::Gateway.plan(state: @state, resolved: @direct_egress,
                                              additional: if @plan.additional_resolver_key
                                                            nil
                                                          else
                                                            @plan.config.dig('dns', 'additional_resolver')
                                                          end,
                                              redirects: resolved_redirects(existing_redirect_targets),
                                              **@dns_resolution)
        write_gateway_plan
      end

      def existing_redirect_targets
        definitions = @plan.definitions.slice(*@plan.config.dig('network', 'redirects').map do |entry|
          Network::Redirects.target_key(entry)
        end)
        ids = definitions.to_h { |key, _| [key, recorded(key)] }
        definitions.to_h { |key, definition| [key, service_resource(definition, expected_id: ids[key])] }
      end

      def resolved_redirects(resources)
        Network::Redirects.new(entries: @plan.config.dig('network', 'redirects'), network: @plan.network,
                               subnet: @plan.subnet).resolve(definitions: @plan.definitions, resources: resources)
      end

      def refresh_redirects
        redirects = resolved_redirects(@observed)
        return if redirects == @gateway_plan.fetch('redirects')

        @store.resource_lock('gateway-policy').synchronize do
          @gateway_plan['redirects'] = redirects
          write_gateway_plan
          apply_gateway_policy
        end
      end

      def resolve_direct_egress
        entries = @plan.config.dig('network', 'egress').flat_map do |scope, grants|
          @direct_resolver.resolve(grants).entries.map { |entry| entry.merge('scope' => scope) }
        end
        Network::DirectEgress::Resolved.new(entries)
      end

      def activate_dns
        content = @plan.files.corefile_content(**@dns_resolution, additional: @plan.additional_resolver(@observed))
        changed = DNSConfiguration.new(plan: @plan, runtime: @runtime, inventory: @inventory,
                                       persist: method(:save)).activate(content, resources: @observed)
        @changed = changed || @changed
        record_dns_definition(@observed.fetch('dns'), @plan.definitions.fetch('dns'))
      end

      def service_keys
        @plan.definitions.keys | @inventory.fetch('services').keys
      end

      def summary(report, verify:)
        running = report.values.all? { |value| value == 'running' }
        { 'Control plane' => running ? 'running' : 'degraded',
          'Readiness' => 'not checked; empeira up verifies readiness',
          'Workspace network' => running ? 'running' : 'unhealthy',
          'Network policy' => gateway_policy_status(report, verify: verify),
          'Persistent volumes' => @inventory.fetch('volumes').size.to_s }
      end

      def gateway_policy_status(report, verify:)
        return 'not checked; use empeira status --verify' unless verify
        return 'unverified; gateway is not running' unless report['Gateway'] == 'running'
        return 'unverified; workspace bridge preparation not recorded' unless @inventory['bridge_prepared']

        @store.resource_lock('bridge-policy').synchronize do
          return 'unverified; infrastructure reconciliation in progress' unless current_policy_instance?

          reconcile_bridge('check')
        end
        result = @runtime.service_exec(@observed.fetch('gateway'), [Network::Gateway::EXECUTABLE, 'check',
                                                                    '/empeira-gateway/gateway.json'], timeout: 3)
        result.success? ? 'verified' : 'unverified; firewall/routing reconcile required'
      rescue Providers::ExecutionError
        'unverified; workspace bridge attachment reconcile required'
      end

      def current_policy_instance?
        current = @store.load
        current && !current['destroying'] && !current['stopping'] &&
          current['generation'] == @state['generation'] &&
          current.dig('resources', 'network', 'id') == @state.dig('resources', 'network', 'id')
      end

      def readiness(key, resource)
        return 'missing' unless resource

        verify_networks!(key, resource)
        definition = @plan.definitions[key]
        return 'stale' if definition && resource.dig('labels', 'io.empeira.definition') != definition.fingerprint

        resource['state']
      end

      def check_images(definitions: @plan.definitions)
        @desired_images = {}
        @runtime.with_local_images do
          definitions.each_value do |definition|
            @store.operation&.check!
            image = definition.options.fetch('image')
            @runtime.ensure_image(image, recipe: definition.options['recipe'],
                                         files: definition.options.fetch('build_files', {}))
            @desired_images[image] = @runtime.image_id(image)
          end
        end
      end

      def prepare_postgres
        return unless @plan.database?

        @health.wait('postgres', @observed)
        checkpoint = database_setup_checkpoint
        return if @inventory['database_setup'] == checkpoint && @health.postgres_initialized

        save if @inventory.delete('database_setup')
        result = @runtime.service_exec(@observed.fetch('postgres'),
                                       ['psql', '-X', '-U', 'postgres', '-d', 'puppetdb', '-v', 'ON_ERROR_STOP=1',
                                        '-f', '/empeira/setup.sql'])
        raise Error, 'PostgreSQL roles and pg_trgm initialization failed' unless result.success?

        @changed = true
        @inventory['database_setup'] = checkpoint
        save
      end

      def database_setup_checkpoint
        { 'id' => @inventory.fetch('volumes').fetch(@plan.volume('postgres-data').key).fetch('id'),
          'fingerprint' => Digest::SHA256.file(@plan.files.path('database-setup.sql')).hexdigest }
      end

      # rubocop:disable-next Metrics/AbcSize -- Host mount preparation is protected separately from server readiness waits.
      def prepare_server
        critical do
          refresh_eyaml_keys if @plan.eyaml_staged?
          Runtime::MountProbe.new(runtime: @runtime).verify(@observed.fetch('server'),
                                                            [@plan.repository_mounts, @plan.eyaml_mounts,
                                                             @plan.project_server_mounts].flatten)
        end
        @health.wait('server', @observed)
        reconcile_server_environment
        critical do
          if @plan.database?
            Server::RelayCertificate.new(context: @context).prepare(runtime: @runtime,
                                                                    server: @observed.fetch('server'))
          end
        end
      end

      def reconcile_server_environment
        environment = Server::EnvironmentConfiguration.new(runtime: @runtime, plan: @plan)
        if environment.reconcile(@observed.fetch('server'))
          @changed = true
          @health.wait('server', @observed)
        end

        environment.verify!(@observed.fetch('server'))
      end

      def refresh_eyaml_keys
        result = @runtime.service_exec(@observed.fetch('server'),
                                       ['/bin/sh', '/empeira-server/start.sh', 'refresh-eyaml'])
        raise Error, 'Puppet Server EYAML key staging failed; inspect server logs' unless result.success?
      end

      def prepare_puppetdb
        return unless @plan.database?

        @progress.stage(85, 'Starting PuppetDB...')
        critical { reconcile('puppetdb-backend') }
        @health.wait('puppetdb-backend', @observed)
        critical { reconcile('puppetdb') }
        @health.wait('puppetdb', @observed)
      end

      def finish_reconciliation
        critical { remove_disabled }
        @health.wait('dns', @observed)
        @health.wait('proxy', @observed) if @plan.proxy?
        critical do
          update_hosts(reload_proxy: true) if @plan.proxy?
          @inventory['stopped'] = false
          save
          @plan.additional_configurations.prune
        end
      end

      def load_state(state = @store.load)
        @state = state || {}
        @inventory = @state['control_plane'] || { 'services' => {}, 'volumes' => {}, 'egress' => nil }
        @inventory.delete('environment_cache')
        @plan.subnet = @state.dig('peer_network', 'subnet')
        @plan.browser_enabled = @inventory.fetch('services').key?('browser')
        @changed = false
        @proxy_bindings_changed = false
      end

      def save
        @state['control_plane'] = @inventory
        @store.write(@state)
      end

      def check_network_architecture!
        services = @inventory.fetch('services')
        return if services.empty? || services.key?('gateway')

        raise Error,
              'Workspace network architecture changed; destroy this alpha workspace with its previous version first'
      end

      def capture_services
        definitions = service_keys.to_h { |key| [key, identity(key)] }
        expected = @inventory.fetch('services').transform_values { |record| record['id'] }
        @service_snapshot = @runtime.inspect_services(definitions, expected_ids: expected)
        @observed = @service_snapshot.slice(*@plan.definitions.keys).compact
      end

      def service_resource(definition, expected_id:)
        unless @service_snapshot&.key?(definition.key)
          return @runtime.inspect_service(definition,
                                          expected_id: expected_id)
        end

        resource = @service_snapshot[definition.key]
        definition.verify!(resource, expected_id: expected_id)
        resource
      end

      def prepare_storage
        storage = Storage.new(runtime: @runtime, plan: @plan, inventory: @inventory, persist: method(:save))
        @changed = storage.prepare || @changed
      end

      def reconcile(key)
        definition = @plan.definitions(dns: @dns).fetch(key)
        resource = service_resource(definition, expected_id: recorded(key))
        if resource && stale?(key, resource, definition)
          remove(key)
          resource = nil
        end
        resource ||= create_service(definition)
        start_service(resource)
        observe_service(key, definition, resource.fetch('id'))
        configure_route(key)
        update_hosts
      end

      def reconcile_browser(key, definition)
        resource = service_resource(definition, expected_id: recorded(key))
        if resource && stale?(key, resource, definition)
          remove(key)
          resource = nil
        end
        resource ||= create_service(definition)
        start_service(resource)
        observe_service(key, definition, resource.fetch('id'))
        configure_route(key)
      end

      def record_browser_address
        address = @observed.fetch('browser').dig('networks', @plan.network, 'IPAddress')
        raise Error, 'Browser service has no address in the isolated network' if address.nil? || address.empty?

        IPAddr.new(address)
        @plan.files.write('browser-address', "#{address}\n")
      rescue IPAddr::InvalidAddressError
        raise Error, 'Browser service has an invalid address in the isolated network'
      end

      def require_initialized_browser_workspace!
        return if @state['control_plane']

        raise Error, "Workspace control plane is not initialized. Start the workspace with 'empeira up' first."
      end

      def require_browser_access_network!
        return if observed_egress

        raise Error, "Required browser access network is not running. Start the workspace with 'empeira up' first."
      end

      def require_running_service!(key)
        definition = @plan.definitions.fetch(key)
        resource = service_resource(definition, expected_id: recorded(key))
        require_service_running!(key, resource)
        if resource.dig('labels', 'io.empeira.definition') != definition.fingerprint
          raise Error, "Required service #{key} is stale. Run 'empeira up' first."
        end

        verify_networks!(key, resource)
        @observed[key] = resource
        address = resource.dig('networks', @plan.network, 'IPAddress')
        require_service_address!(key, address)

        address
      end

      def require_service_running!(key, resource)
        return if resource && resource.fetch('state') == 'running'

        raise Error, "Required service #{key} is not running. Start the workspace with 'empeira up' first."
      end

      def require_service_address!(key, address)
        return unless address.nil? || address.empty?

        raise Error, "Required service #{key} has no workspace address. Run 'empeira up' first."
      end

      def observe_service(key, definition, id)
        @observed[key] = service_resource(definition, expected_id: id)
        require_started!(key, @observed.fetch(key))
        attach_browser_ui_if_needed(key, definition, id)
        verify_networks!(key, @observed.fetch(key))
        verify_address!(key, @observed.fetch(key), definition)
        @service_snapshot[key] = @observed.fetch(key) if @service_snapshot
      end

      def attach_browser_ui_if_needed(key, definition, id)
        return unless key == 'browser-ui' && !@observed.fetch(key).fetch('networks').key?(@plan.network)

        @runtime.attach_egress(Network::Definition.new(workspace: @context.workspace, policy: Network::Policy.new),
                               @observed.fetch(key))
        @service_snapshot&.delete(key)
        @observed[key] = service_resource(definition, expected_id: id)
      end

      def require_started!(key, resource)
        return if resource.fetch('state') == 'running'

        raise StartupFailure.new(key: key, resource: resource, engine: @context.container_engine)
      end

      def update_hosts(reload_proxy: false)
        # A running container can still be initializing Squid. Defer HUP until its listener is ready.
        changed = Discovery.new(plan: @plan, runtime: @runtime, state: @state, store: @store).refresh(
          services: @observed, node_resources: discovery_nodes, reload_proxy: reload_proxy,
          force_proxy_reload: @proxy_configuration_changed || @proxy_bindings_changed
        )
        @proxy_bindings_changed = changed || @proxy_bindings_changed
        @changed = true if @plan.proxy? && (changed || @proxy_configuration_changed)
      end

      def discovery_nodes
        return @discovery_nodes if @discovery_nodes

        records = @state.fetch('nodes', {}).select { |_, record| record['provider'] == 'container' }
        definitions = records.transform_values do |record|
          Node::Definition.new(hostname: record.fetch('hostname'), workspace: @context.workspace)
        end
        ids = records.transform_values { |record| record['id'] }
        @discovery_nodes = definitions.empty? ? {} : @runtime.inspect_services(definitions, expected_ids: ids)
      end

      def start_service(resource)
        return if resource.fetch('state') == 'running'

        @runtime.start_service(resource)
        @service_snapshot&.delete(resource.dig('labels', 'io.empeira.purpose'))
        @changed = true
      end

      def stale?(key, resource, definition)
        definition_changed?(key, resource, definition) ||
          image_changed?(resource, definition) || address_changed?(resource, definition) ||
          (!%w[dns gateway].include?(key) && resource['dns'] != [@dns])
      end

      def definition_changed?(key, resource, definition)
        return false if resource.dig('labels', 'io.empeira.definition') == definition.fingerprint
        return true unless key == 'dns'

        desired = dns_checkpoint(resource, definition.options)
        return false if @inventory['dns_definition'] == desired

        previous = @previous_dns_options
        previous.nil? || Infrastructure::Definition.fingerprint(previous) !=
          resource.dig('labels', 'io.empeira.definition') || dns_checkpoint(resource, previous) != desired
      end

      def dns_checkpoint(resource, options)
        { 'id' => resource.fetch('id'),
          'fingerprint' => Infrastructure::Definition.fingerprint(options.except('configuration', 'dns',
                                                                                 'runtime_environment', 'runtime_ip')) }
      end

      def record_dns_definition(resource, definition)
        checkpoint = dns_checkpoint(resource, definition.options)
        return if @inventory['dns_definition'] == checkpoint

        @inventory['dns_definition'] = checkpoint
        save
      end

      def address_changed?(resource, definition)
        expected = definition.options['runtime_ip']
        observed = resource.dig('networks', @plan.network, 'IPAddress')
        # Native runtimes can clear observed addresses until a retained container starts.
        return false if %w[created configured exited stopped].include?(resource['state']) && observed.to_s.empty?

        expected && observed != expected
      end

      def verify_address!(key, resource, definition)
        return unless address_changed?(resource, definition)

        raise Error, "#{key} did not acquire its reserved workspace address #{definition.options.fetch('runtime_ip')}"
      end

      def image_changed?(resource, definition)
        resource['image_id'] != @desired_images&.fetch(definition.options.fetch('image'), nil)
      end

      def create_service(definition)
        @service_snapshot&.delete(definition.key)
        @inventory.fetch('services')[definition.key] = { 'id' => nil }
        save
        resource = @runtime.create_service(definition)
        @inventory.fetch('services')[definition.key] = { 'id' => resource.fetch('id') }
        save
        @changed = true
        resource
      end

      def verify_networks!(key, resource)
        allowed = [@plan.network]
        allowed << egress.backend_name if %w[gateway browser-ui].include?(key)
        unless resource.fetch('networks').key?(@plan.network) &&
               resource.fetch('networks').keys.all? { |name| allowed.include?(name) } &&
               valid_ports?(key, resource)
          raise Providers::OwnershipError, "#{key} has unexpected network attachments or published ports"
        end
      end

      def valid_ports?(key, resource)
        return Browser.valid_ports?(resource) if key == 'browser-ui'

        resource.fetch('ports').empty? && resource.fetch('published_ports', {}).values.all?(&:nil?)
      end

      def reconcile_proxy
        return unless @plan.proxy?

        reconcile('proxy')
      end

      def configure_route(key)
        return if %w[gateway browser-ui].include?(key)

        Network::Gateway.new(context: @context, runtime: @runtime, state: @state).route(@observed.fetch(key))
      rescue Providers::ExecutionError
        resource = @runtime.inspect_service(identity(key), expected_id: recorded(key))
        require_started!(key, resource) if resource
        raise
      end

      def lockdown_existing_gateway
        resource = service_resource(identity('gateway'), expected_id: recorded('gateway'))
        return unless resource && resource['state'] == 'running'

        lockdown_gateway(resource)
      rescue Error
        @runtime.stop_service(resource) if resource
        raise
      end

      # rubocop:disable-next Metrics/AbcSize -- Uplink attachment is ordered behind verified lockdown.
      def reconcile_gateway
        resource = service_resource(identity('gateway'), expected_id: recorded('gateway'))
        if resource && resource['state'] != 'running' && resource.fetch('networks').key?(egress.backend_name)
          @runtime.detach_egress(egress, resource)
        end
        reconcile('gateway')
        lockdown_gateway(@observed.fetch('gateway'))
        require_scoped_egress_capability
        require_redirect_capability
        attach_gateway('gateway')
        apply_gateway_policy
      rescue StandardError
        resource = @observed['gateway']
        @runtime.stop_service(resource) if resource
        # Failure recovery must observe the stopped gateway, not the earlier snapshot; otherwise
        # its lockdown targets a stopped container and replaces the original error.
        @service_snapshot&.delete('gateway')
        raise
      end

      def lockdown_gateway(resource)
        return if @gateway_locked_id == resource.fetch('id')

        @store.resource_lock('gateway-policy').synchronize { gateway_command(resource, 'lockdown') }
        @gateway_locked_id = resource.fetch('id')
      end

      # rubocop:disable-next Metrics/AbcSize -- Negotiate legacy TCP and extended DNS capability without fallback.
      def require_redirect_capability
        return if @plan.config.dig('network', 'redirects').empty?

        result = @runtime.service_exec(@observed.fetch('gateway'),
                                       [Network::Gateway::EXECUTABLE, 'redirects-capability'])
        protocols = @plan.config.dig('network', 'redirects').map do |entry|
          entry.fetch('from').fetch('protocol', 'tcp')
        end
        supported = protocols.include?('udp') ? ['tcp-udp-redirects-v2'] : %w[tcp-redirects-v1 tcp-udp-redirects-v2]
        return if result.success? && supported.include?(result.stdout.strip)

        raise Error, 'Gateway does not support transparent IPv4 TCP/UDP redirects; configure a compatible ' \
                     'images.direct_egress image'
      end

      def require_scoped_egress_capability
        return if @gateway_plan.fetch('entries').empty?

        result = @runtime.service_exec(@observed.fetch('gateway'),
                                       [Network::Gateway::EXECUTABLE, 'scoped-egress-capability'])
        return if result.success? && result.stdout.strip == 'scoped-egress-v1'

        raise Error, 'Gateway does not support scoped direct egress; configure a compatible images.direct_egress image'
      end

      def apply_gateway_policy
        @store.resource_lock('gateway-policy').synchronize do
          @store.operation&.check!
          write_gateway_plan
          # An uncertain apply must force fresh lockdown during failure recovery.
          @gateway_locked_id = nil
          gateway_command(@observed.fetch('gateway'), 'apply', '/empeira-gateway/gateway.json')
          record_gateway_policy
        end
      end

      def write_gateway_plan
        @store.resource_lock('gateway-policy').synchronize do
          @store.operation&.check!
          current = @store.load
          @gateway_plan['blocked'] = Network::Gateway.blocked_addresses(current) if current
          @plan.files.write('gateway.json', JSON.generate(@gateway_plan))
        end
      end

      def record_gateway_policy
        fingerprint = Infrastructure::Definition.fingerprint(@gateway_plan)
        return if @inventory['gateway_policy'] == fingerprint

        @changed = true
        @inventory['gateway_policy'] = fingerprint
        save
      end

      def gateway_command(resource, *arguments)
        result = @runtime.service_exec(resource, [Network::Gateway::EXECUTABLE, *arguments])
        return if result.success?

        details = Execution::Diagnostics.command(result, operation: "Gateway #{arguments.first}",
                                                         tool: Network::Gateway::EXECUTABLE)
        raise Error, "Gateway firewall reconcile failed; workspace egress remains blocked\n#{details}"
      end

      def attach_gateway(key)
        resource = @observed.fetch(key)
        return if resource.fetch('networks').key?(egress.backend_name)

        @runtime.attach_egress(egress, resource)
        @observed[key] = @runtime.inspect_service(identity(key), expected_id: recorded(key))
        @service_snapshot[key] = @observed.fetch(key) if @service_snapshot
        @changed = true
      end

      def ensure_egress
        resource = observed_egress
        unless resource
          save
          resource = @runtime.create_network(definition: egress).resource
          @changed = true
        end
        return if @inventory['egress'] == resource.id

        @inventory['egress'] = resource.id
        save
      end

      def observed_egress
        expected = @inventory['egress']
        resource = @runtime.inspect_network(identifier: egress.backend_name)
        egress.verify_ownership!(resource, expected_id: expected)
        if resource.nil? && expected && @runtime.inspect_network(identifier: expected)
          raise Providers::OwnershipError, 'Recorded egress network exists under a different name'
        end
        return unless resource

        egress.verify_definition!(resource)
        egress.verify_isolation!(resource)
        resource
      end

      def remove_disabled
        (@inventory.fetch('services').keys - @plan.definitions.keys).each { |key| remove(key) }
        update_hosts
      end

      def remove_egress
        result = @runtime.remove_network(definition: egress, expected_id: @inventory['egress'])
        @changed ||= result.changed
        @inventory['egress'] = nil
        save if @state['control_plane']
      end

      def remove(key)
        return unless @inventory.fetch('services').key?(key)

        @changed = @runtime.remove_service(identity(key), expected_id: recorded(key)) || @changed
        @inventory.fetch('services').delete(key)
        @inventory.delete('gateway_policy') if key == 'gateway'
        @inventory.delete('proxy_reload') if key == 'proxy'
        @inventory.delete('dns_definition') if key == 'dns'
        @observed.delete(key)
        @service_snapshot&.delete(key)
        save
      end

      def recorded(key)
        @inventory.fetch('services').dig(key, 'id')
      end

      def identity(key)
        Services::Definition.new(key: key, workspace: @context.workspace)
      end

      def egress
        Network::Egress.new(workspace: @context.workspace, policy: Network::Policy.new)
      end
    end
  end
end
