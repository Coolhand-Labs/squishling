# frozen_string_literal: true

require "stringio"

module Squishling
  module Adapters
    # Internal (not public API). A message's content for the RubyLLM adapter: its text, and its files (an Image or
    # Document, see Adapter::Request) as RubyLLM attachments. Inside Squishling::Adapters, RubyLLM is the adapter, so
    # the gem is ::RubyLLM.
    module RubyLLMAttachments
      module_function

      # A message's text and its files as RubyLLM attachments (nil when it has none). label names the call in an error.
      def split(content, label)
        return [content, nil] unless content.is_a?(Array)

        text = content.filter_map { |part| part[:text] if part[:type] == :text }.join("\n\n")
        files = content.filter_map { |part| attachment(part[:image] || part[:file], label) if part[:type] != :text }
        [text, files]
      end

      # An image given by URL is built with its media type. Without one RubyLLM downloads the URL from this process to
      # read the type from the response (any host it can reach, redirects followed), so a URL image that doesn't say
      # what it is, by its extension or a media_type:, is a ConfigurationError rather than a request.
      def attachment(file, label)
        return url_attachment(file, label) if file.url?

        source = StringIO.new(file.data)
        return ::RubyLLM::Attachment.new(source, filename: file.filename, resolution: file.detail) if file.is_a?(Image)

        ::RubyLLM::Attachment.new(source, filename: file.filename, mime_type: file.media_type)
      end

      def url_attachment(file, label)
        unless file.media_type
          raise ConfigurationError,
            "#{label}: the RubyLLM adapter needs the media type of an image given by URL, so it doesn't download " \
            "the URL to find out: use Squishling::Image.from_url(url, media_type: \"image/png\") (or a URL ending " \
            "in .png, .jpg, .jpeg, .gif, or .webp)"
        end

        ::RubyLLM::Attachment.new(file.url, mime_type: file.media_type, resolution: file.detail)
      end
    end
  end
end
