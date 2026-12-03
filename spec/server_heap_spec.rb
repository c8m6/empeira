# frozen_string_literal: true

require 'empeira/cli/main'

RSpec.describe 'Server JVM heap configuration' do
  def configuration(server = {})
    File.write(File.join(@directory, '.empeira.yaml'), YAML.dump('server' => server))
    Empeira::Configuration::Loader.new(project_path: @directory).load
  end

  def arguments(server = {})
    configuration(server).dig('server', 'runtime', 'java_arguments')
  end

  { 1536 => [256, 768], 2048 => [341, 1024], 4096 => [682, 2048],
    8192 => [1365, 4096], 16_384 => [2730, 8192], 1537 => [256, 768] }.each do |memory, (initial, maximum)|
    it "derives a bounded initial and maximum heap for #{memory} MiB" do
      expect(arguments('memory' => memory)).to eq(["-Xms#{initial}m", "-Xmx#{maximum}m"])
    end
  end

  it 'retains the previous default JVM arguments' do
    expect(arguments).to eq(%w[-Xms256m -Xmx768m])
  end

  it 'uses explicit arguments unchanged instead of adding automatic heap flags' do
    explicit = %w[-Xms512m -Xmx2g -Dexample=value -XX:+UseG1GC]
    expect(arguments('memory' => 4096, 'runtime' => { 'java_arguments' => explicit })).to eq(explicit)
    expect(arguments('runtime' => { 'java_arguments' => ['-Xmx1G'] })).to eq(['-Xmx1G'])
    expect(arguments('runtime' => { 'java_arguments' => %w[-Xms262144k -Xmx805306368] }))
      .to eq(%w[-Xms262144k -Xmx805306368])
  end

  it 'validates the native long heap aliases as well as -Xms and -Xmx' do
    explicit = %w[-XX:MinHeapSize=128m -XX:InitialHeapSize=256m -XX:MaxHeapSize=1g]
    expect(arguments('runtime' => { 'java_arguments' => explicit })).to eq(explicit)
  end

  { 'string' => '-Xmx1g', 'empty array' => [], 'missing maximum' => ['-Xms256m'],
    'zero' => ['-Xmx0m'], 'negative' => ['-Xmx-1g'], 'fractional' => ['-Xmx1.5g'],
    'missing size' => ['-Xmx'], 'invalid units' => ['-Xmx10z'], 'unaligned bytes' => ['-Xmx12345'],
    'non-string' => [123], 'whitespace' => ['-Xmx1g -Xms256m'], 'control character' => ["-Xmx1g\n"],
    'argument file' => ['@hidden-options', '-Xmx1g'],
    'initial above maximum' => %w[-Xms1g -Xmx512m], 'limit exhausted' => ['-Xmx1536m'],
    'limit exceeded' => ['-Xmx2g'], 'duplicate maximum' => %w[-Xmx512m -Xmx1g],
    'aliased maximum' => %w[-Xmx512m -XX:MaxHeapSize=1g],
    'aliased initial' => %w[-Xms128m -XX:InitialHeapSize=256m -Xmx1g],
    'minimum above initial' => %w[-XX:MinHeapSize=512m -Xms256m -Xmx1g],
    'malformed alias' => ['-XX:MaxHeapSize1g'] }.each do |description, explicit|
    it "rejects #{description} with a configuration path" do
      expect { arguments('runtime' => { 'java_arguments' => explicit }) }
        .to raise_error(Empeira::ConfigurationError, /server.runtime.java_arguments/)
    end
  end

  it 'reports the container memory relationship and does not echo opaque arguments' do
    explicit = %w[-Xmx2g -Dexample=synthetic-private-value]
    expect { arguments('runtime' => { 'java_arguments' => explicit }) }
      .to raise_error(Empeira::ConfigurationError) do |error|
        expect(error.message).to include('server.runtime.java_arguments', 'server.memory', 'non-heap')
        expect(error.message).not_to include('synthetic-private-value')
      end
  end

  it 'passes the effective list through the existing custom-image environment mapping' do
    configuration('memory' => 4096, 'runtime' => { 'environment_keys' => { 'java_args' => 'CUSTOM_JAVA_ARGS' } })
    context = Empeira::Application.new(project_path: @directory).context
    server = Empeira::ControlPlane::Plan.new(context: context).definitions.fetch('server')
    environment = server.options.fetch('environment')
    expect(environment).to include('CUSTOM_JAVA_ARGS' => '-Xms682m -Xmx2048m')
    expect(environment).not_to have_key('OPENVOXSERVER_JAVA_ARGS')
  end

  it 'displays effective automatic and explicit arguments through config show' do
    [nil, %w[-Xms512m -Xmx1g]].each do |explicit|
      configuration('memory' => 4096, 'runtime' => { 'java_arguments' => explicit })
      output = StringIO.new
      command = Empeira::CLI::Config.new
      allow(command).to receive(:say) { |text| output.write(text) }
      Dir.chdir(@directory) { command.show }
      expect(YAML.safe_load(output.string).dig('server', 'runtime', 'java_arguments'))
        .to eq(explicit || %w[-Xms682m -Xmx2048m])
    end
  end

  it 'changes only the server fingerprint when its heap or memory changes' do
    fingerprints = [{}, { 'memory' => 4096 }, { 'runtime' => { 'java_arguments' => ['-Xmx512m'] } }].map do |server|
      configuration(server)
      context = Empeira::Application.new(project_path: @directory).context
      Empeira::Infrastructure::Definition.new(context: context).component_fingerprints
    end
    fingerprints.drop(1).each do |changed|
      expect(changed.fetch('server')).not_to eq(fingerprints.first.fetch('server'))
      expect(changed.except('server')).to eq(fingerprints.first.except('server'))
    end
  end
end
