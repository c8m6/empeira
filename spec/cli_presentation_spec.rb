# frozen_string_literal: true

require 'empeira/cli/main'
require 'stringio'
require 'pty'

RSpec.describe Empeira::CLI::Presentation, :files_only do
  let(:screen) { StringIO.new }
  let(:error) { StringIO.new }
  let(:environment) { { 'TERM' => 'xterm-256color' } }
  let(:presentation) { described_class.new(output: screen, error: error, environment: environment) }
  let(:records) do
    [{ 'hostname' => 'demo.example.test', 'provider' => 'container', 'runtime' => 'podman',
       'os' => 'ubuntu', 'version' => '26.04', 'state' => 'running', 'last_puppet_exit' => 2 },
     { 'hostname' => 'a-much-longer-hostname-01.dev.example.test', 'provider' => 'vm', 'runtime' => 'qemu',
       'os' => 'debian', 'version' => '12', 'state' => 'stopped', 'last_puppet_exit' => 6, 'network' => 'reserved' }]
  end

  before do
    allow(screen).to receive(:tty?).and_return(true)
    allow(error).to receive(:tty?).and_return(true)
  end

  def plain(text)
    text.gsub(/\e\[[0-9;]*m/, '')
  end

  # rubocop:disable-next Metrics/AbcSize -- Assert column count, visible start positions and trailing padding together.
  def expect_node_columns(text)
    rows = plain(text).lines.map { |line| line.chomp.split(/ {2,}/) }
    expect(rows.map(&:size)).to all(eq(7))
    starts = plain(text).lines.map do |line|
      line.to_enum(:scan, /\S+/).map { Regexp.last_match.begin(0) }
    end
    expect(starts.uniq.size).to eq(1)
    expect(plain(text).lines).to all(satisfy { |line| !line.chomp.end_with?(' ') })
  end

  it 'aligns dynamic columns for mixed providers and long hostnames using visible widths' do
    records.first['hostname'] = "#{'a' * 63}.#{'b' * 63}.#{'c' * 63}.example.test"
    presentation.nodes(records)
    expect_node_columns(screen.string)
    expect(screen.string).to include("\e[32mrunning\e[0m", "\e[32m2\e[0m", "\e[31mstopped\e[0m", "\e[31m6\e[0m")
  end

  it 'keeps interactive alignment when NO_COLOR disables colors' do
    environment['NO_COLOR'] = '1'
    presentation.nodes(records)
    expect_node_columns(screen.string)
    expect(screen.string).not_to include("\e[")
    screen.truncate(0)
    screen.rewind
    presentation.status('Server' => 'running', 'Control plane' => 'degraded')
    expect(screen.string).to eq("Server:        running\nControl plane: degraded\n")
  end

  it 'aligns status keys and colors the whole diagnostic without substring false positives' do
    presentation.status('Server' => 'stale', 'Readiness' => 'not checked; empeira up verifies readiness',
                        'Network policy' => 'unverified; gateway is not running', 'Unknown' => 'not running')
    expect(screen.string).to include("Server:         \e[33mstale\e[0m",
                                     "\e[33mnot checked; empeira up verifies readiness\e[0m",
                                     "\e[33munverified; gateway is not running\e[0m", 'Unknown:        not running')
    expect(plain(screen.string).lines.map { |line| line.index(/\S.*$/, line.index(':') + 1) }.uniq).to eq([16])
  end

  { 32 => %w[running up current consistent satisfied verified ready isolated],
    33 => ['stale', 'degraded', 'not checked', 'incomplete', 'preparing', 'created', 'configured', 'paused',
           'restarting', 'removing', 'stopping', 'unrecorded', 'recoverable; local state incomplete',
           'unverified; firewall/routing reconcile required', 'stale runtime definition',
           'unverifiable (development build)'],
    31 => ['unhealthy', 'failed', 'missing', 'stopped', 'unsatisfied', 'absent', 'down; persistent data retained',
           'exited', 'dead', 'incompatible', 'mismatch; restore owning runtime for cleanup',
           'unsafe; isolation cannot be verified', 'unsafe isolation'] }.each do |code, states|
    states.each do |state|
      it "classifies #{state} semantically" do
        presentation.status('State' => state)
        expect(screen.string).to eq("State: \e[#{code}m#{state}\e[0m\n")
      end
    end
  end

  [nil, '-', 'unknown', 'not required', 'none recorded', 'reserved', 'not running', 'unhealthyish', '6'].each do |value|
    it "leaves #{value.inspect} neutral" do
      presentation.status('State' => value)
      expect(screen.string).to eq("State: #{value}\n")
    end
  end

  [0, 2, 1, 4, 6, 124, 126, 127, 130, 255, nil].each do |code|
    it "renders Puppet detailed exit #{code.inspect} with its actual success or failure meaning" do
      records.first['last_puppet_exit'] = code
      presentation.nodes(records.take(1))
      color = [0, 2].include?(code) ? 32 : 31
      value = code.nil? ? '-' : "\e[#{color}m#{code}\e[0m"
      expect(screen.string.lines.last).to include("  #{value}")
    end
  end

  it 'keeps empty lists useful and fills absent interactive values' do
    presentation.nodes([])
    expect(screen.string.lines.size).to eq(1)
    expect(screen.string).to include('HOSTNAME', 'NETWORK')
    screen.truncate(0)
    screen.rewind
    presentation.nodes([{}])
    expect(screen.string.lines.last.split).to eq(Array.new(7, '-'))
    expect(screen.string).not_to include("\e[")
  end

  it 'leaves unknown node states neutral' do
    records.first['state'] = 'future-state'
    records.first['last_puppet_exit'] = nil
    presentation.nodes(records.take(1))
    expect(screen.string).to include('future-state')
    expect(screen.string).not_to include("\e[")
  end

  %i[screen error].each do |stream|
    it "preserves the original bytes with #{stream} redirected" do
      allow(public_send(stream)).to receive(:tty?).and_return(false)
      presentation.nodes(records + [{}])
      presentation.status('Server' => 'running', 'Readiness' => 'not checked; use empeira up')
      expect(screen.string).to eq(
        "HOSTNAME PROVIDER RUNTIME OS/VERSION STATE PUPPET_EXIT NETWORK\n" \
        "demo.example.test container podman ubuntu/26.04 running 2 -\n" \
        "a-much-longer-hostname-01.dev.example.test vm qemu debian/12 stopped 6 reserved\n   " \
        "/  - -\nServer: running\nReadiness: not checked; use empeira up\n"
      )
    end
  end

  { 'TERM' => 'dumb', 'CI' => 'true' }.each do |key, value|
    it "preserves the original presentation for #{key}=#{value}" do
      environment[key] = value
      presentation.status('Server' => 'running', 'Control plane' => 'degraded')
      expect(screen.string).to eq("Server: running\nControl plane: degraded\n")
    end
  end

  it 'uses the existing terminal color policy' do
    expect(Empeira::Execution::Terminal).to receive(:color?).with(output: screen, error: error,
                                                                  environment: environment).and_return(false)
    presentation.status('State' => 'running')
    expect(screen.string).not_to include("\e[")
  end

  it 'forwards exactly one observation through each supported CLI command' do
    app = instance_double(Empeira::Application)
    infrastructure = instance_double(Empeira::Infrastructure::Service)
    nodes = instance_double(Empeira::Node::Service)
    allow(Empeira::Application).to receive(:new).and_return(app)
    allow(app).to receive_messages(infrastructure: infrastructure, nodes: nodes)
    expect(infrastructure).to receive(:status).once.with(verify: true).and_return('Server' => 'running')
    expect(nodes).to receive(:list).once.and_return(records)
    expect { Empeira::CLI::Main.start(%w[status --verify]) }.to output("Server: running\n").to_stdout
    expect { Empeira::CLI::Main.start(%w[node list]) }.to output(/HOSTNAME PROVIDER RUNTIME/).to_stdout
  end

  def prepare_cli_fixture
    fixture = File.join(@directory, 'fixture.rb')
    File.write(fixture, <<~RUBY)
      require '#{File.expand_path('../lib/empeira', __dir__)}'
      require '#{File.expand_path('../lib/empeira/cli/main', __dir__)}'
      service = Object.new
      service.define_singleton_method(:list) { #{records.inspect} }
      service.define_singleton_method(:status) { |**| { 'Server' => 'running', 'Control plane' => 'degraded' } }
      application = Struct.new(:nodes, :infrastructure).new(service, service)
      Empeira::CLI::Base.class_eval do
        no_commands { define_method(:application) { |**| application } }
      end
    RUBY
    ['-r', fixture, File.expand_path('../bin/empeira', __dir__)]
  end

  def read_terminal(reader, lines:)
    result = +''
    loop do
      result << reader.readpartial(4096)
      break if result.count("\n") >= lines
    end
    result.delete("\r")
  rescue EOFError, Errno::EIO
    result.delete("\r")
  end

  it 'renders the real CLI through a native PTY, including NO_COLOR without losing layout' do
    arguments = prepare_cli_fixture
    [nil, '1'].each do |no_color|
      PTY.open do |reader, writer|
        result = Empeira::Execution::Runner.new.stream(
          RbConfig.ruby, arguments: [*arguments, 'node', 'list'], output: writer, error: writer,
                         environment: { 'TERM' => 'xterm', 'CI' => nil, 'NO_COLOR' => no_color }
        )
        # Keep the slave open until all three short fixture rows are read; macOS flushes it on close.
        text = Timeout.timeout(5) { read_terminal(reader, lines: records.size + 1) }
        writer.close
        expect(result).to be_success, text
        expect_node_columns(text)
        expect(text.include?("\e[32m")).to eq(no_color.nil?)
      end
    end
  end

  it 'keeps actual pipes and file redirection byte compatible and ANSI free' do
    arguments = [*prepare_cli_fixture, 'status']
    runner = Empeira::Execution::Runner.new
    pipe = runner.run(RbConfig.ruby, arguments: arguments, environment: { 'TERM' => 'xterm', 'CI' => nil })
    path = File.join(@directory, 'redirected-output')
    File.open(path, 'w') do |file|
      result = runner.stream(RbConfig.ruby, arguments: arguments, output: file, error: file)
      expect(result).to be_success, File.read(path)
    end
    expect(pipe).to be_success
    expect(pipe.stdout).to eq("Server: running\nControl plane: degraded\n")
    expect(File.read(path)).to eq(pipe.stdout)
  end
end
