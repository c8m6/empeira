# frozen_string_literal: true

require_relative '../support/puppetdb_queries'

RSpec.describe 'Real server JVM heap', :integration do
  include PuppetDBQueries

  Empeira::Runtime.registry.names.each do |engine|
    context engine do
      let(:project) { Pathname(@directory).join('control') }
      let(:locations) { Empeira::Platform::Locations.new(home: File.join(@directory, 'user-home'), environment: {}) }
      let(:app) do
        Empeira::Application.new(project_path: project, locations: locations,
                                 overrides: { 'runtime' => { 'container_engine' => engine } })
      end
      let(:runtime) { Empeira::Runtime.registry.build(engine, context: app.context, runner: app.runner) }

      before do
        skip 'Set EMPEIRA_INTEGRATION=server-heap for real JVM checks' unless
          ENV['EMPEIRA_INTEGRATION'] == 'server-heap'
        skip 'Runtime not selected' unless ENV.fetch('EMPEIRA_HEAP_RUNTIMES', engine).split(',').include?(engine)

        initialize_project(project)
        project.join('manifests').mkpath
        project.join('manifests/site.pp').write(<<~PUPPET)
          Integer[1, 1200].each |$index| {
            file { "/tmp/empeira-heap-${index}": ensure => absent }
          }
        PUPPET
        runtime.check_available!
        expect(app.context.project.path).to eq(project.realpath)
        expect(locations.workspace(app.context.workspace).to_s).to start_with(@directory)
        source = Empeira::ControlPlane::Plan.instance_method(:server_environment).source_location.first
        expect(source).to eq(File.expand_path('../../lib/empeira/control_plane/plan.rb', __dir__))
        @available = true
      end

      after do
        next unless @available

        cli('destroy')
        filter = "label=io.empeira.workspace=#{app.context.workspace.id}"
        [%w[ps --all --quiet], %w[network ls --quiet], %w[volume ls --quiet]].each do |arguments|
          result = app.runner.run(engine, arguments: [*arguments, '--filter', filter])
          expect(result).to be_success
          expect(result.stdout.strip).to be_empty
        end
      end

      it 'applies automatic and explicit heaps, compiles catalogs and retains nodes, CA and database data' do
        configure(1536)
        cli('up')
        cli('node', 'run', 'heap-node')
        node_id = node_record.fetch('id')
        ca = runtime.service_exec(service('server'), %w[cat /etc/puppetlabs/puppet/ssl/certs/ca.pem]).stdout
        data = services.slice('postgres', 'puppetdb', 'puppetdb-backend')
        expect(ca).to include('BEGIN CERTIFICATE')
        cases = [[1536, %w[-Xms256m -Xmx768m], nil], [2048, %w[-Xms341m -Xmx1024m], nil],
                 [4096, %w[-Xms682m -Xmx2048m], nil], [4096, %w[-Xms512m -Xmx1g], %w[-Xms512m -Xmx1g]]]
        cases.each do |memory, expected, explicit|
          configure(memory, explicit)
          cli('up')
          verify_jvm(memory, expected)
          expect(services.slice(*data.keys)).to eq(data)
          expect(node_record.fetch('id')).to eq(node_id)
          certificate = runtime.service_exec(service('server'), %w[cat /etc/puppetlabs/puppet/ssl/certs/ca.pem])
          expect(certificate.stdout).to eq(ca)
          cli('node', 'puppet', 'heap-node')
          verify_catalog
          ids = services
          expect(cli('up').stdout).to include('already ready')
          expect(services).to eq(ids)
        end
      end

      # rubocop:disable-next Metrics/AbcSize -- Exercise the real local CLI with isolated home and runtime selection.
      def cli(*arguments)
        result = app.runner.run(RbConfig.ruby,
                                arguments: ['-r', File.expand_path('../support/isolated_cli_locations.rb', __dir__),
                                            File.expand_path('../../bin/empeira', __dir__),
                                            *arguments, '--container-engine', runtime.name],
                                environment: { 'EMPEIRA_TEST_HOME' => locations.home.to_s },
                                directory: project, timeout: 600)
        expect(result).to be_success, Empeira::Execution::Diagnostics.clean(result.stdout + result.stderr)
        result
      end

      def configure(memory, arguments = nil)
        server = { 'memory' => memory, 'runtime' => { 'java_arguments' => arguments } }
        project.join('.empeira.yaml').write(YAML.dump('server' => server))
      end

      def service(key)
        runtime.inspect_service(Empeira::Services::Definition.new(key: key, workspace: app.context.workspace))
      end

      def node_record
        Empeira::Infrastructure::Store.new(context: app.context).load.fetch('nodes').fetch('heap-node')
      end

      def services
        plan = Empeira::ControlPlane::Plan.new(context: app.context)
        runtime.inspect_services(plan.definitions).transform_values { |resource| resource.fetch('id') }
      end

      # rubocop:disable-next Metrics/AbcSize -- Compare observed process argv and the native memory limit.
      def verify_jvm(memory, expected)
        result = runtime.service_exec(service('server'), [Empeira::ControlPlane::Health::RUBY, '-e', jvm_probe])
        expect(result).to be_success
        expect(JSON.parse(result.stdout).flatten.grep(/\A-Xm[sx]/)).to match_array(expected)
        identifier = service('server').fetch('id')
        limit = app.runner.run(runtime.name, arguments: ['inspect', '--format', '{{.HostConfig.Memory}}', identifier])
        expect(limit).to be_success
        expect(limit.stdout.to_i).to eq(memory * 1024 * 1024)
      end

      def jvm_probe
        <<~RUBY
          require 'json'
          arguments = Dir.glob('/proc/[0-9]*/cmdline').filter_map do |path|
            argv = File.binread(path).split("\\0")
            argv if File.basename(argv.first.to_s) == 'java'
          rescue Errno::ENOENT, Errno::EACCES
            nil
          end
          puts JSON.generate(arguments)
        RUBY
      end

      def verify_catalog
        arguments = [*Empeira::Server::HTTP.arguments,
                     'http://puppetdb.empeira.internal:8080/pdb/query/v4/catalogs/heap-node']
        catalog = JSON.parse(query_until(service('server'), arguments))
        expect(catalog.fetch('resources').fetch('data').count { |row| row.fetch('type') == 'File' }).to eq(1200)
      end
    end
  end
end
