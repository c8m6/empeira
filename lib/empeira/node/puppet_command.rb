# frozen_string_literal: true

module Empeira
  module Node
    # Filters belong to a single invocation, never to the persisted node definition.
    class PuppetCommand
      TAG = /\A[[:alnum:]_][[:alnum:]_:.-]*\z/

      def initialize(tags: nil, skip_tags: nil)
        @tags = tag_list(tags, '--tags')
        @skip_tags = tag_list(skip_tags, '--skip-tags')
      end

      def arguments
        args = [Certificates::PUPPET, 'agent', '--test', '--detailed-exitcodes', '--waitforcert', '0',
                '--color', Execution::Terminal.color? ? 'ansi' : 'false']
        args.push('--tags', @tags) if @tags
        args.push('--skip_tags', @skip_tags) if @skip_tags
        args
      end

      private

      def tag_list(value, option)
        return if value.nil?

        tags = value.split(',', -1).map(&:strip)
        return tags.join(',').freeze if tags.any? && tags.all? { |tag| TAG.match?(tag) }

        raise Error, "#{option} expects a comma-separated list of Puppet tags"
      end
    end
  end
end
