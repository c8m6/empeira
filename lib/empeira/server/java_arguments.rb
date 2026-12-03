# frozen_string_literal: true

module Empeira
  module Server
    # Validate heap bounds before passing the argument tokens through an image's environment mapping.
    module JavaArguments
      PATH = 'server.runtime.java_arguments'
      MIB = 1024 * 1024
      HEAP_OPTIONS = { '-Xms' => :initial, '-Xmx' => :maximum,
                       '-XX:InitialHeapSize=' => :initial, '-XX:MaxHeapSize=' => :maximum,
                       '-XX:MinHeapSize=' => :minimum }.freeze

      def self.resolve(server)
        maximum = server.fetch('memory') / 2
        arguments = server.fetch('runtime').fetch('java_arguments') ||
                    ["-Xms#{[maximum / 3, 1].max}m", "-Xmx#{maximum}m"]
        validate!(arguments, memory: server.fetch('memory'))
        arguments
      end

      def self.validate!(arguments, path = PATH, memory: nil)
        return if arguments.nil?

        unless arguments.is_a?(Array) && arguments.all? { |item| token?(item) }
          raise ConfigurationError, "#{path} must be null or an array of JVM argument tokens without whitespace"
        end

        sizes = heap_sizes(arguments, path)
        validate_bounds!(sizes, path, memory)
      end

      def self.token?(item)
        item.is_a?(String) && item.start_with?('-') && !item.match?(/[[:space:][:cntrl:]]/)
      end

      def self.heap_sizes(arguments, path)
        arguments.each_with_object({}) do |argument, sizes|
          option = HEAP_OPTIONS.keys.find { |prefix| argument.start_with?(prefix.delete_suffix('=')) }
          next unless option

          kind = HEAP_OPTIONS.fetch(option)
          raise ConfigurationError, "#{path} contains duplicate #{kind} heap settings" if sizes.key?(kind)

          value = argument.delete_prefix(option)
          sizes[kind] = heap_size(value, path)
        end
      end

      def self.heap_size(value, path)
        match = /\A([0-9]+)([kmg]?)\z/i.match(value)
        if match
          multiplier = { '' => 1, 'k' => 1024, 'm' => MIB, 'g' => 1024 * MIB }.fetch(match[2].downcase)
          size = match[1].to_i * multiplier
          return size if size.positive? && (size % 1024).zero?
        end
        raise ConfigurationError, "#{path} heap sizes must be positive multiples of 1024 bytes " \
                                  '(optional k, m or g suffix)'
      end

      def self.validate_bounds!(sizes, path, memory)
        maximum = sizes[:maximum]
        raise ConfigurationError, "#{path} requires -Xmx or -XX:MaxHeapSize=" unless maximum

        ordered = sizes.values.all? { |size| size <= maximum } &&
                  sizes.fetch(:minimum, 0) <= sizes.fetch(:initial, maximum)
        raise ConfigurationError, "#{path} requires minimum heap <= initial heap <= maximum heap" unless ordered
        return unless memory && maximum >= memory * MIB

        raise ConfigurationError, "#{path} maximum heap must be smaller than server.memory to leave non-heap memory"
      end
    end
  end
end
