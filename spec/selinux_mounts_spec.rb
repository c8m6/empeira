# frozen_string_literal: true

RSpec.describe Empeira::Runtime::SelinuxMounts do
  let(:context) { Empeira::Application.new(project_path: @directory).context }
  let(:state) { context.locations.workspace(context.workspace).join('services') }
  let(:repository) { File.join(@directory, 'hieradata') }

  before do
    FileUtils.mkdir_p([state, repository])
    File.write(state.join('hosts'), '')
  end

  def service_arguments(engine, mounts, key: 'fixture', **options)
    runtime = Empeira::Runtime.registry.build(engine, context: context,
                                                      runner: instance_double(Empeira::Execution::Runner))
    definition = Empeira::Services::Definition.new(key: key, workspace: context.workspace, network: 'fixture',
                                                   memory: 64, image: 'fixture:1', mounts: mounts, **options)
    runtime.send(:create_service_arguments, definition)
  end

  def mounts(arguments)
    arguments.each_cons(2).filter_map { |flag, value| value if flag == '--mount' }
  end

  def security_options(arguments)
    arguments.each_cons(2).filter_map { |flag, value| value if flag == '--security-opt' }
  end

  it 'labels owned state mounts and keeps SELinux separation for services without user content' do
    arguments = service_arguments('podman', ["type=bind,src=#{state},dst=/empeira-gateway,readonly",
                                             "type=bind,src=#{state}/hosts,dst=/etc/hosts,readonly",
                                             'type=tmpfs,dst=/run'])
    expect(mounts(arguments)).to eq(["type=bind,src=#{state},dst=/empeira-gateway,relabel=shared,readonly",
                                     "type=bind,src=#{state}/hosts,dst=/etc/hosts,relabel=shared,readonly",
                                     'type=tmpfs,dst=/run'])
    expect(security_options(arguments)).not_to include('label=disable')
    expect(arguments.first).to eq('create')
  end

  it 'never relabels user content and disables label separation for that service instead' do
    arguments = service_arguments('podman', ["type=bind,src=#{state},dst=/empeira,readonly",
                                             "type=bind,src=#{repository},dst=/hiera,readonly",
                                             'type=bind,src=/etc/empeira-missing/key.pem,dst=/key.pem,readonly'],
                                  key: 'server')
    expect(mounts(arguments)).to include("type=bind,src=#{repository},dst=/hiera,readonly",
                                         'type=bind,src=/etc/empeira-missing/key.pem,dst=/key.pem,readonly')
    expect(mounts(arguments).grep(/relabel/)).to eq(["type=bind,src=#{state},dst=/empeira,relabel=shared,readonly"])
    expect(security_options(arguments).count('label=disable')).to eq(1)
    expect(arguments[0, 3]).to eq(['create', '--security-opt', 'label=disable'])
  end

  it 'does not treat a sibling path with the same prefix as owned state' do
    sibling = "#{context.locations.workspace(context.workspace)}-other"
    FileUtils.mkdir_p(sibling)
    arguments = service_arguments('podman', ["type=bind,src=#{sibling},dst=/data,readonly"])
    expect(mounts(arguments)).to eq(["type=bind,src=#{sibling},dst=/data,readonly"])
    expect(security_options(arguments)).not_to include('label=disable')
  end

  it 'only disables label separation for the built-in server and relays' do
    mount = "type=bind,src=#{repository},dst=/data,readonly"
    %w[server puppetdb browser-ui].each do |key|
      expect(security_options(service_arguments('podman', [mount], key: key))).to include('label=disable')
    end
    %w[gateway dns puppetdb-backend browser fixture].each do |key|
      arguments = service_arguments('podman', [mount], key: key)
      expect(security_options(arguments)).not_to include('label=disable')
      expect(mounts(arguments)).to eq([mount])
    end
  end

  it 'never relabels symlink escapes, missing paths or another workspace' do
    alias_path = state.join('foreign')
    File.symlink(repository, alias_path)
    other = context.locations.workspace(context.workspace).dirname.join('other-workspace')
    FileUtils.mkdir_p(other)
    external = [alias_path, alias_path.join('missing'), state.join('missing'), other].map do |path|
      "type=bind,src=#{path},dst=/data,readonly"
    end
    expect(mounts(service_arguments('podman', external, key: 'server'))).to eq(external)
  end

  it 'keeps an explicit label option and leaves services without bind mounts unchanged' do
    explicit = service_arguments('podman', ["type=bind,src=#{repository},dst=/data"],
                                 key: 'server', security_options: ['label=type:container_runtime_t'])
    expect(security_options(explicit)).to eq(['label=type:container_runtime_t'])
    plain = service_arguments('podman', [])
    expect(security_options(plain)).to be_empty
  end

  it 'never rewrites option-like image commands or treats them as explicit security options' do
    command = ['--mount', "type=bind,src=#{state},dst=/data", '--security-opt', 'label=custom']
    arguments = service_arguments('podman', ["type=bind,src=#{repository},dst=/data"], key: 'server',
                                            command: command)
    expect(arguments.last(command.size)).to eq(command)
    expect(security_options(arguments.take(arguments.size - command.size))).to include('label=disable')
  end

  it 'leaves Docker service mounts unchanged' do
    arguments = service_arguments('docker', ["type=bind,src=#{state},dst=/empeira,readonly",
                                             "type=bind,src=#{repository},dst=/hiera,readonly"])
    expect(mounts(arguments)).to eq(["type=bind,src=#{state},dst=/empeira,readonly",
                                     "type=bind,src=#{repository},dst=/hiera,readonly"])
    expect(security_options(arguments)).to be_empty
  end
end
