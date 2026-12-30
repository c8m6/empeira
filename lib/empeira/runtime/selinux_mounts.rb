# frozen_string_literal: true

require 'pathname'

module Empeira
  module Runtime
    # SELinux confines rootless Podman services as container_t, which can read neither Empeira's
    # state files nor user content with its original host labels. Existing bind sources inside
    # the current workspace receive a shared label. Only built-in services that require foreign
    # files may run without label separation; other services retain their confinement.
    # Podman ignores both options on hosts without SELinux.
    class SelinuxMounts
      RELABEL = 'relabel=shared'
      DISABLE = 'label=disable'
      FOREIGN_MOUNT_SERVICES = %w[server puppetdb browser-ui].freeze

      def initialize(state_root:)
        @state_root = canonical(state_root)
      end

      def apply(arguments, service_key:)
        foreign = false
        result = arguments.each_cons(2).with_index.each_with_object(arguments.dup) do |((flag, value), index), copy|
          next unless flag == '--mount' && bind?(value)

          if owned?(source(value))
            copy[index + 1] = relabel(value)
          else
            foreign = true
          end
        end
        foreign && FOREIGN_MOUNT_SERVICES.include?(service_key) ? disable_labels(result) : result
      end

      private

      def bind?(mount)
        mount.split(',').include?('type=bind')
      end

      def source(mount)
        mount.split(',').find { |part| part.start_with?('src=', 'source=') }&.split('=', 2)&.last
      end

      def owned?(path)
        return false unless path && @state_root

        candidate = canonical(path)
        candidate && (candidate == @state_root || candidate.to_s.start_with?("#{@state_root}/"))
      end

      def relabel(mount)
        parts = mount.split(',')
        return mount if parts.any? { |part| part.start_with?('relabel=') }

        destination = parts.index { |part| part.start_with?('dst=', 'destination=', 'target=') }
        parts.insert(destination ? destination + 1 : parts.size, RELABEL).join(',')
      end

      def disable_labels(arguments)
        present = arguments.each_cons(2).any? do |flag, value|
          flag == '--security-opt' && value.start_with?('label=')
        end
        return arguments if present

        arguments.dup.insert(1, '--security-opt', DISABLE)
      end

      def canonical(path)
        Pathname.new(path).realpath
      rescue SystemCallError
        nil
      end
    end
  end
end
