# frozen_string_literal: true

require 'empeira/cli/main'
require_relative 'support/runtime_execution'

RSpec.describe Empeira::CLI::Main do
  around { |example| Dir.chdir(@directory) { example.run } }

  def cli(*args)
    preload = File.expand_path('support/isolated_cli_locations.rb', __dir__)
    Empeira::Execution::Runner.new.run(RbConfig.ruby,
                                       arguments: ['-r', preload, File.expand_path('../bin/empeira', __dir__), *args],
                                       environment: { 'EMPEIRA_TEST_HOME' => File.join(@directory, 'user-home') },
                                       directory: @directory, timeout: 15)
  end

  it 'reports development version and help' do
    expect(cli('--version').stdout).to eq("Empeira development\n")
    result = cli('help')
    expect(result).to be_success
    expect(result.stdout).to include('config', 'status', 'node', 'images', 'update', 'browser', 'completion')
  end

  it 'loads host preferences in the real CLI and lets an explicit runtime override win' do
    File.write(File.join(@directory, 'user-home', '.empeira.yaml'), 'runtime: {container_engine: docker}')
    expect(YAML.safe_load(cli('config', 'show').stdout).dig('runtime', 'container_engine')).to eq('docker')
    explicit = cli('config', 'show', '--container-engine', 'podman')
    expect(YAML.safe_load(explicit.stdout).dig('runtime', 'container_engine')).to eq('podman')
  end

  it 'displays defaults and validates them successfully' do
    result = cli('config', 'show')
    expect(result).to be_success
    expect(YAML.safe_load(result.stdout)['runtime']['container_engine']).to eq('podman')
    expect(cli('config', 'validate')).to be_success
  end

  it 'loads a selected repository and honors runtime overrides' do
    File.write(File.join(@directory, '.empeira.yaml'), "node_defaults:\n  memory: 4096\n")
    result = cli('config', 'show', '--container-engine', 'docker')
    expect(result).to be_success
    data = YAML.safe_load(result.stdout)
    expect(data['runtime']['container_engine']).to eq('docker')
    expect(data['node_defaults']).to include('memory' => 4096, 'cpus' => 2)
  end

  it 'returns a useful failure for invalid YAML configuration' do
    File.write(File.join(@directory, '.empeira.yaml'), 'node_defaults: {cpus: 0}')
    result = cli('config', 'validate')
    expect(result.exit_status).to eq(1)
    expect(result.stderr).to include('node_defaults.cpus must be a positive integer')
    expect(result.stdout).to be_empty
  end

  it 'documents SSH as an explicit command and retains full validation for existing-resource access' do
    expect(cli('node', 'help').stdout).to include('ssh HOSTNAME', 'shell HOSTNAME')
    File.write(File.join(@directory, '.empeira.yaml'),
               YAML.dump('proxy' => { 'nodes' => { 'global' => ['https://invalid.example'] } }))
    %w[shell console ssh logs list stop].each do |operation|
      args = ['node', operation]
      args << 'test-node' unless operation == 'list'
      expect(cli(*args).stderr).to include('proxy.nodes.global')
    end
    expect(cli('node', 'destroy', 'test-node')).to be_success
  end

  it 'reports skipped optional Hiera mounts and rejects unsupported fields' do
    mount = { 'source' => '../absent', 'type' => 'module', 'name' => 'hieradata' }
    File.write(File.join(@directory, '.empeira.yaml'), YAML.dump('hiera' => { 'mounts' => [mount] }))
    result = cli('config', 'show')
    expect(result).to be_success
    effective = YAML.safe_load(result.stdout).fetch('effective_hiera_mounts').first
    expect(effective).to include('status' => 'skipped', 'required' => false,
                                 'destination' => '/etc/puppetlabs/code/environments/production/modules/hieradata')
    File.write(File.join(@directory, '.empeira.yaml'), 'hiera: {directories: []}')
    expect(cli('config', 'validate').stderr).to include('hiera.directories is not a supported configuration key')
  end

  it 'reports workspace status using the infrastructure service' do
    locations = Empeira::Platform::Locations.new(home: File.join(@directory, 'user-home'), environment: {})
    app = Empeira::Application.new(project_path: @directory, runner: RuntimeExecution.new, locations: locations)
    allow(Empeira::Application).to receive(:new).and_return(app)
    expect { described_class.start(['status']) }
      .to output(/Workspace:.*Empeira version:.*Infrastructure: down.*Infrastructure fingerprint:/m).to_stdout
  end

  it 'forwards explicit policy verification to the infrastructure service' do
    app = Empeira::Application.new(project_path: @directory)
    infrastructure = instance_double(Empeira::Infrastructure::Service)
    allow(Empeira::Application).to receive(:new).and_return(app)
    allow(app).to receive(:infrastructure).and_return(infrastructure)
    expect(infrastructure).to receive(:status).with(verify: true).and_return('Network policy' => 'verified')
    expect { described_class.start(%w[status --verify]) }.to output(/Network policy: verified/).to_stdout
  end

  it 'routes update all through the project-independent update service' do
    service = instance_double(Empeira::Updates::Service)
    allow(Empeira::Updates::Service).to receive(:new).and_return(service)
    expect(Empeira::Application).not_to receive(:new)
    expect(service).to receive(:update).with('all')
    expect { described_class.start(%w[update all]) }.to output(/Updating Empeira, images and modules/).to_stdout
  end

  it 'rejects self-update from a checkout without invoking a package manager' do
    result = cli('self-update')
    expect(result.exit_status).to eq(1)
    expect(result.stderr).to include('regular RubyGems installation', 'Git checkouts', 'Bundler')
  end

  it 'reports the verified self-update version without constructing a project application' do
    previous = instance_double(Gem::Specification, version: Gem::Version.new('1.0'))
    service = instance_double(Empeira::Updates::Service, self_update: [previous, Gem::Version.new('1.1')])
    allow(Empeira::Updates::Service).to receive(:new).and_return(service)
    expect(Empeira::Application).not_to receive(:new)
    expect { described_class.start(['self-update']) }
      .to output(/Updating Empeira via RubyGems.*updated successfully.*Installed version: 1.1/m).to_stdout
  end

  it 'routes update modules through the independent update plane' do
    application = Empeira::Application.new(project_path: @directory)
    service = instance_double(Empeira::Updates::Service)
    allow(application).to receive(:updates).and_return(service)
    expect(application).not_to receive(:infrastructure)
    allow(Empeira::Application).to receive(:new).and_return(application)
    expect(service).to receive(:update).with('modules')
    described_class.start(%w[update modules])
  end

  it 'keeps read-only commands usable with an unsatisfied requirement' do
    File.write(File.join(@directory, '.empeira.yaml'), 'requirements: {empeira: ">= 999.0"}')
    %w[show validate].each { |operation| expect(cli('config', operation)).to be_success }
    expect(cli('--version')).to be_success
    expect(cli('up').stderr).to include('version requirement is not satisfied')
    expect(cli('down').stderr).to include('version requirement is not satisfied')
  end

  it 'defaults node run to container and accepts an explicit container provider identically' do
    service = instance_double(Empeira::Node::Service)
    allow(Empeira::Node::Service).to receive(:new).and_return(service)
    expect(service).to receive(:run).twice do |request|
      expect(request.provider).to eq('container')
    end
    described_class.start(%w[node run host1])
    described_class.start(%w[node run host1 --provider container])
    expect(cli('node', 'help', 'run').stdout).to include('default: container')
  end

  it 'rejects unknown logical providers' do
    result = cli('node', 'run', 'host1', '--provider', 'qemu')
    expect(result).not_to be_success
    expect(result.stderr).to include('container', 'vm')
  end

  it 'passes command arguments after -- literally and forwards a confirmed guest exit code' do
    service = instance_double(Empeira::Node::Service)
    allow(Empeira::Node::Service).to receive(:new).and_return(service)
    arguments = ['sh', '-c', 'printf "%s" "$1"; exit 6', 'sh', 'literal $(touch forbidden); --timeout']
    expect(service).to receive(:exec).with(name: 'test.example.net', arguments: arguments, timeout: 120)
                                     .and_return(Empeira::Execution::Result.new(stdout: '', stderr: '', exit_status: 6,
                                                                                timed_out: false))
    expect do
      described_class.start(['node', 'exec', 'test.example.net', '--timeout', '120', '--', *arguments])
    end.to raise_error(SystemExit) { |error| expect(error.status).to eq(6) }
  end

  it 'documents separate exec, interactive shell and serial console commands' do
    expect(cli('node', 'help').stdout).to include('exec HOSTNAME', 'shell HOSTNAME', 'console HOSTNAME')
    expect(cli('node', 'help', 'exec').stdout).to include('--timeout', 'unlimited', 'without SSH')
  end

  it 'turns node options into a provider-neutral request' do
    service = instance_double(Empeira::Node::Service)
    allow(Empeira::Node::Service).to receive(:new).and_return(service)
    expect(service).to receive(:run) do |request|
      expect(request.to_h).to eq(hostname: 'host1', provider: 'vm', os: 'debian', version: '12',
                                 memory: 2048, cpus: 4)
    end
    described_class.start(['node', 'run', 'host1', '--provider', 'vm', '--os', 'debian', '--version', '12',
                           '--memory', '2048', '--cpus', '4'])
  end

  it 'passes both Puppet tag options to initial and explicit runs' do
    service = instance_double(Empeira::Node::Service)
    allow(Empeira::Node::Service).to receive(:new).and_return(service)
    expect(service).to receive(:run) do |request, puppet:|
      expect(request.hostname).to eq('web1')
      expect(puppet.arguments.last(2)).to eq(%w[--skip_tags profile::users,profile::certificates])
    end
    expect(service).to receive(:puppet) do |name:, puppet:|
      expect(name).to eq('web1')
      expect(puppet.arguments.last(4)).to eq(%w[--tags profile::web --skip_tags profile::users])
    end
    described_class.start(%w[node run web1 --skip-tags profile::users,profile::certificates])
    described_class.start(%w[node puppet web1 --tags=profile::web --skip-tags profile::users])
  end

  %w[run puppet].each do |command|
    it "documents both filters and rejects invalid tag lists before node #{command}" do
      expect(cli('node', 'help', command).stdout).to include('--tags', '--skip-tags')
      result = cli('node', command, 'web1', '--tags', 'profile::web,,file')
      expect(result.exit_status).to eq(1)
      expect(result.stderr).to include('--tags expects a comma-separated list')
    end
  end

  %w[--tags --skip-tags].each do |option|
    it "rejects a missing #{option} value instead of running an unfiltered catalog" do
      result = cli('node', 'puppet', 'web1', option)
      expect(result.exit_status).to eq(1)
      expect(result.stderr).to include(option)
    end
  end

  it 'rejects the removed per-node Internet switches' do
    %w[--internet --no-internet].each do |option|
      result = cli('node', 'run', 'host1', option)
      expect(result).not_to be_success
      expect(result.stderr).to include('Unknown switches')
    end
  end

  %w[0 -2 2.5 invalid].each do |memory|
    it "rejects invalid memory override #{memory}" do
      result = cli('node', 'run', 'host1', '--provider', 'container', '--memory', memory)
      expect(result.exit_status).to eq(1)
      expect(result.stderr).to include('node_defaults.memory must be a positive integer')
    end
  end

  it 'requires the shared control plane before a VM can start' do
    result = cli('node', 'run', 'host1', '--provider', 'vm')
    expect(result.exit_status).to eq(1)
    expect(result.stderr).to include('empeira up first')
  end

  [
    %w[images list]
  ].each do |command|
    it "explicitly fails for the future command #{command.join(' ')}" do
      result = cli(*command)
      expect(result.exit_status).to eq(1)
      expect(result.stderr).to include('This command is not implemented yet.')
    end
  end

  it 'lists an empty workspace and gives actionable errors for absent nodes' do
    expect(cli('node', 'list')).to be_success
    expect(cli('node', 'list').stdout).to include('HOSTNAME PROVIDER RUNTIME')
    runtime = instance_double(Empeira::Runtime::Container, check_available!: true)
    allow(Empeira::Runtime::Podman).to receive(:new).and_return(runtime)
    expect do
      described_class.start(['node', 'run', 'host1', '--provider', 'container'])
    end.to raise_error(Empeira::Error, /empeira up first/)
    %w[start stop puppet shell ssh logs].each do |operation|
      expect do
        described_class.start(['node', operation, 'missing'])
      end.to raise_error(Empeira::Providers::NotFound, /Node does not exist/)
    end
  end

  it 'passes through the SSH client exit status without creating a progress overlay' do
    result = Empeira::Execution::Result.new(stdout: '', stderr: '', exit_status: 7, timed_out: false)
    nodes = instance_double(Empeira::Node::Service)
    allow(Empeira::Node::Service).to receive(:new).and_return(nodes)
    expect(nodes).to receive(:ssh).with(name: 'host1', user: nil, identity: nil, port: nil).and_return(result)
    expect(Empeira::CLI::ProgressRenderer).not_to receive(:new)
    expect do
      described_class.start(%w[node ssh host1])
    end.to raise_error(SystemExit) { |error| expect(error.status).to eq(7) }
  end

  it 'passes independent SSH user and identity overrides to the node service' do
    result = Empeira::Execution::Result.new(stdout: '', stderr: '', exit_status: 0, timed_out: false)
    nodes = instance_double(Empeira::Node::Service)
    allow(Empeira::Node::Service).to receive(:new).and_return(nodes)
    expect(nodes).to receive(:ssh).with(name: 'host1', user: 'deploy', identity: '/synthetic/key',
                                        port: nil).and_return(result)
    described_class.start(['node', 'ssh', 'host1', '--user', 'deploy', '--identity', '/synthetic/key'])
    expect(cli('node', 'help', 'ssh').stdout).to include('--user', '--identity')
  end

  it 'parses an explicit system SSH guest port before dispatch' do
    result = Empeira::Execution::Result.new(stdout: '', stderr: '', exit_status: 0, timed_out: false)
    nodes = instance_double(Empeira::Node::Service)
    allow(Empeira::Node::Service).to receive(:new).and_return(nodes)
    expect(nodes).to receive(:ssh).with(name: 'host1', user: nil, identity: nil, port: 2222).and_return(result)
    described_class.start(%w[node ssh host1 --port 2222])
  end

  %w[0 65536 22.5 invalid].each do |port|
    it "rejects invalid CLI SSH port #{port} without connecting" do
      result = cli('node', 'ssh', 'host1', '--port', port)
      expect(result).not_to be_success
      expect(result.stderr).to include('SSH port must be an integer from 1 to 65535')
    end
  end

  it 'explains additive proxy policy without requiring a running node' do
    proxy = { 'enabled' => true, 'global' => ['forgeapi.puppet.com'],
              'rules' => [{ 'hosts' => ['*-web-*'], 'allow' => ['github.com'] }] }
    File.write(File.join(@directory, '.empeira.yaml'), YAML.dump('proxy' => { 'nodes' => proxy }))
    result = cli('proxy', 'show', 'LAB-web-1-01.example')
    expect(result).to be_success
    expect(result.stdout).to include('lab-web-1-01.example', 'Global:', 'Matched rules:',
                                     '*-web-*', 'Allowed:', 'github.com', 'All workspace nodes may use this policy',
                                     'bootstrap destinations are separate')
  end

  it 'rejects unknown commands and misspelled options' do
    expect(cli('unknown')).not_to be_success
    expect(cli('config', 'show', '--contaner-engine', 'docker')).not_to be_success
  end
end
