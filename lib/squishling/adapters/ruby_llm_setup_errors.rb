# frozen_string_literal: true

module Squishling
  module Adapters
    # Internal (not public API). Which failures from RubyLLM are the developer's setup mistakes rather than failed
    # requests, for the RubyLLM adapter. Inside Squishling::Adapters, RubyLLM is the adapter, so the gem is ::RubyLLM.
    #
    # RubyLLM raises some errors while it renders the request, before anything is sent, so there is no response and
    # no provider text: a file type the model can't take (the registry is often behind, so Adapter#media_types may have
    # let it through) and a server tool the provider has no alias for. A retry can't fix either. They are named by
    # class, not by the lack of a response (a bare RubyLLM::Error without one is not necessarily a setup mistake). A
    # certificate that doesn't verify is the same kind of mistake, as the OpenAI-compatible adapter treats it.
    module RubyLLMSetupErrors
      module_function

      def setup?(error)
        certificate_failure?(error) || (error.response.nil? && local_class?(error))
      end

      # What to say about it: the class (and, for a local error, its message, which names no provider text), or the
      # certificate failure's class alone, since the handshake's own text can name a host.
      def describe(error)
        if certificate_failure?(error)
          return "TLS certificate verification failed (#{error.class}); check the provider's base URL and the CA " \
                 "certificates"
        end

        "RubyLLM can't render the request (#{error.class}: #{error.message})"
      end

      def local_class?(error)
        error.is_a?(::RubyLLM::UnsupportedAttachmentError) || error.is_a?(::RubyLLM::UnsupportedServerToolError)
      end

      # RubyLLM reports a failed TLS handshake as a ConnectionError whose cause is Faraday's SSLError. Only a
      # certificate that doesn't verify is a setup mistake; any other handshake failure may pass.
      def certificate_failure?(error)
        tls = error.is_a?(::RubyLLM::ConnectionError) ? error.cause : error
        tls.is_a?(Faraday::SSLError) && tls.message.include?("certificate verify failed")
      end
    end
  end
end
