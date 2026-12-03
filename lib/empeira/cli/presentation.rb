# frozen_string_literal: true

module Empeira
  module CLI
    # Keep terminal layout and semantic colors separate from resource observation.
    class Presentation
      HEADERS = %w[HOSTNAME PROVIDER RUNTIME OS/VERSION STATE PUPPET_EXIT NETWORK].freeze
      ANSI = /\e\[[0-9;]*m/
      COLORS = {
        green: %w[running up current consistent satisfied verified ready isolated],
        yellow: ['stale', 'degraded', 'not checked', 'incomplete', 'preparing', 'created', 'configured',
                 'paused', 'restarting', 'removing', 'stopping', 'unrecorded', 'recoverable', 'unverified',
                 'stale runtime definition', 'unverifiable (development build)'],
        red: ['unhealthy', 'failed', 'missing', 'stopped', 'unsatisfied', 'absent', 'down', 'exited', 'dead',
              'incompatible', 'mismatch', 'unsafe', 'unsafe isolation']
      }.flat_map { |color, states| states.map { |state| [state, color] } }.to_h.freeze
      CODES = { green: 32, yellow: 33, red: 31 }.freeze

      def initialize(output: $stdout, error: $stderr, environment: ENV)
        @output = output
        options = { output: output, error: error, environment: environment }
        @interactive = Execution::Terminal.interactive?(**options)
        @color = Execution::Terminal.color?(**options)
      end

      def status(report)
        width = report.keys.map { |key| visible_width(key) }.max || 0
        report.each do |key, value|
          label = @interactive ? pad("#{key}:", width + 1) : "#{key}:"
          @output.puts "#{label} #{state(value)}"
        end
      end

      def nodes(records)
        rows = records.map { |row| node_row(row) }
        return [HEADERS, *rows].each { |row| @output.puts row.join(' ') } unless @interactive

        table([HEADERS, *rows.map { |row| decorate_node(row) }])
      end

      private

      def node_row(row)
        [row['hostname'], row['provider'], row['runtime'], "#{row['os']}/#{row['version']}",
         row['state'], row['last_puppet_exit'] || '-', row['network'] || '-'].map(&:to_s)
      end

      def decorate_node(row)
        row = row.map { |value| value.empty? ? '-' : value }
        row[3] = '-' if row[3] == '/'
        row[4] = state(row[4])
        row[5] = puppet_exit(row[5])
        row
      end

      def state(value)
        text = value.to_s
        colorize(text, COLORS[text.split(';', 2).first])
      end

      def puppet_exit(text)
        return text unless text.match?(/\A[0-9]+\z/)

        colorize(text, [0, 2].include?(text.to_i) ? :green : :red)
      end

      def colorize(text, color)
        @color && color ? "\e[#{CODES.fetch(color)}m#{text}\e[0m" : text
      end

      def table(rows)
        widths = rows.transpose.map { |column| column.map { |value| visible_width(value) }.max }
        rows.each do |row|
          @output.puts(row.each_with_index.map do |value, index|
            index == row.size - 1 ? value : pad(value, widths.fetch(index))
          end.join('  '))
        end
      end

      def pad(text, width)
        text + (' ' * [width - visible_width(text), 0].max)
      end

      def visible_width(text)
        text.to_s.gsub(ANSI, '').length
      end
    end
  end
end
