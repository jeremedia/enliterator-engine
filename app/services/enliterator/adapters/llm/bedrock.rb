module Enliterator
  module Adapters
    module LLM
      # AWS Bedrock LLM adapter (Claude on Bedrock by default).
      #
      # Uses the Bedrock Runtime Converse API with a single forced tool
      # ("emit_claims") whose input_schema is RESPONSE_SCHEMA, so the model is
      # compelled to return structured claims. The provider gem is lazy-required;
      # if it is missing we raise a ConfigurationError telling the host what to add.
      #
      # NOTE: model ids change over time and differ per region/account. Never
      # hardcode one — it is read from `model_id`, supplied by the host initializer.
      # A current Anthropic-on-Bedrock id (e.g.
      # "anthropic.claude-3-5-sonnet-20241022-v2:0", or a region-prefixed inference
      # profile id like "us.anthropic.claude-3-5-sonnet-20241022-v2:0") is documented
      # in the README; the host passes whichever is enabled for its account.
      class Bedrock < Base
        # v0.41.1: the signature of a recoverable AWS-credential lapse (an
        # expired SSO session / token), matched against "#{error.class}:
        # #{error.message}". The grant runs on a Bedrock credit and the campaign
        # tier must stay ON bedrock — so an expiry is a re-auth PAUSE the
        # heartbeat defers on, never a fallback to another model. `auth_lapsed?`
        # ANDs this expiry signature with a bedrock scope, so it fires ONLY for
        # bedrock: a non-bedrock token expiry, or a bedrock error that is not an
        # auth lapse (e.g. throttling), returns false. (Shares the expiry
        # signature with Chat::ErrorReport's SSO hint, which is a broader,
        # any-tier concern and stays independent.)
        AUTH_EXPIRY_RX = /ExpiredToken|security token.*expired|InvalidGrant|\bsso\b/i
        BEDROCK_RX     = /bedrock/i

        # True when `error` is a recoverable Bedrock credential lapse (re-auth
        # resolves it), as opposed to a real failure. Scoped to bedrock by
        # construction ("always and only on bedrock"). Pure string match — it
        # never loads the AWS SDK, so the heartbeat may call it on any host
        # (the engine does not depend on aws-sdk-bedrockruntime).
        def self.auth_lapsed?(error)
          return false if error.nil?
          subject = "#{error.class}: #{error.message}"
          subject.match?(BEDROCK_RX) && subject.match?(AUTH_EXPIRY_RX)
        rescue StandardError
          false
        end

        # v0.41.1 broaden: bedrock is the only funded tier (no fallback), so the
        # whole pipeline must survive *transient* bedrock unavailability — a
        # gateway timeout / connection blip / 5xx as well as an expired token.
        # All defer-and-resume on the next beat; only a real fault (bad request,
        # model-not-found, a bug) stays fatal. A timeout carries no tier marker,
        # but deferring-and-retrying a timeout is safe on any tier, so it is not
        # bedrock-scoped (the auth case stays bedrock-scoped via auth_lapsed?).
        # The openai client puts every refused, reset or unresolved connection into one
        # class, APIConnectionError, with nothing but "Connection error." to read. So does
        # a wrong address: the cycle's warning names how many readings it deferred, and
        # the visit what was behind the error. (/x ignores plain spaces, hence the \s.)
        TRANSIENT_RX = /APITimeout|Net::(?:Read|Open)Timeout|timed\sout|\btimeout\b|APIConnectionError|SocketError|
                        ECONN(?:REFUSED|RESET|ABORTED)|E(?:HOST|NET)UNREACH|
                        Connection(?:Failed|Reset)|ServiceUnavailable|\b50[23]\b/ix

        # True when `error` is a transient LLM-availability failure that should
        # defer and resume next beat (an expired token OR a timeout/connection/5xx),
        # as opposed to a real fault. The heartbeat's defer gate.
        def self.unavailable?(error)
          return false if error.nil?
          auth_lapsed?(error) || "#{error.class}: #{error.message}".match?(TRANSIENT_RX) ||
            Enliterator::GatewayBudget.exhausted?(error)
        rescue StandardError
          false
        end

        # @param model_id [String] Bedrock model id / inference profile id (required).
        # @param region   [String] AWS region; defaults to AWS_REGION or us-east-1.
        # @param client   [Object] optional injected client responding to #converse
        #   (specs pass a fake or an Aws::BedrockRuntime::Client with stubbed responses).
        def initialize(model_id:, region: ENV["AWS_REGION"] || "us-east-1", client: nil)
          @model_id = model_id
          @region   = region
          @client   = client
        end

        def model_id
          @model_id
        end

        # +contract+ (v0.3) is an optional `{key => description}` hash. When
        # present the tool's input_schema enums claim `key` to the allowed set and
        # adds an optional top-level `suggestions` array, and the system message
        # gains a controlled-vocabulary block. When absent (the default) the call
        # is byte-identical to v0.2: input_schema.json == RESPONSE_SCHEMA and the
        # original system text.
        def tend(text:, facet:, state:, neighbors:, contract: nil, required: nil, candidates: nil, scope_notes: nil, source_changed: false, holds_several: nil)
          response = client.converse(
            model_id: @model_id,
            system:   [ { text: system_for(contract, required: required, candidates: candidates, scope_notes: scope_notes, source_changed: source_changed, holds_several: holds_several) } ],
            messages: [
              {
                role: "user",
                content: [ { text: build_user(text: text, facet: facet, state: state, neighbors: neighbors) } ]
              }
            ],
            tool_config: {
              tools: [
                {
                  tool_spec: {
                    name: TOOL_NAME,
                    description: "Emit the reconciled claims and overall confidence for this record.",
                    input_schema: { json: schema_for(contract, required: required) }
                  }
                }
              ],
              tool_choice: { tool: { name: TOOL_NAME } }
            }
          )

          Result.new(
            parsed: extract_parsed(response),
            raw:    raw_hash(response),
            tokens: extract_tokens(response)
          )
        end

        private

        # Memoized client. Building it triggers the lazy require so a missing gem
        # surfaces as a ConfigurationError at first real call (never at boot).
        def client
          @client ||= begin
            require_sdk!
            Aws::BedrockRuntime::Client.new(region: @region)
          end
        end

        def require_sdk!
          require "aws-sdk-bedrockruntime"
        rescue LoadError => e
          raise Enliterator::ConfigurationError,
                "Enliterator::Adapters::LLM::Bedrock requires the AWS Bedrock Runtime SDK. " \
                'Add `gem "aws-sdk-bedrockruntime"` to your host Gemfile and run `bundle install`. ' \
                "(#{e.message})"
        end

        # Pull the forced tool's input out of the Converse response and normalize
        # it into the {"claims"=>[...], "confidence"=>Float} shape.
        def extract_parsed(response)
          blocks = dig_content(response)
          tool_block = blocks.find { |b| tool_use_of(b) }
          input = tool_block ? input_of(tool_use_of(tool_block)) : {}
          input = parse_input(input)

          raw_claims = input["claims"]
          claims     = normalize_claims(raw_claims)

          # Parity with Gateway (rule 3: no silent failures): raise ResponseFormatError
          # when a non-empty claims string could not be recovered as an Array, so the
          # visitor records a visible retriable failed visit instead of a phantom lacuna.
          if claims.empty? && raw_claims.is_a?(String) && !raw_claims.strip.empty? &&
               !(JSON.parse(raw_claims) rescue nil).is_a?(Array)
            snippet = raw_claims[0, 200]
            raise Enliterator::Adapters::LLM::ResponseFormatError,
                  "Bedrock received a non-empty claims string that could not be parsed " \
                  "into usable claim hashes. Snippet: #{snippet.inspect}"
          end

          parsed = {
            "claims"     => claims,
            "confidence" => normalize_confidence(input["confidence"])
          }

          # v0.46.1 parity: pass through the contract-path channels the Gateway already
          # emits. Suggestions was dropped here entirely before (a pre-existing gap);
          # absences is the new diagnosis channel. Both keyed by string/symbol tolerance,
          # both only present when the model emits them.
          sugg = input.key?("suggestions") ? input["suggestions"] : input[:suggestions]
          parsed["suggestions"] = normalize_suggestions(sugg) unless sugg.nil?
          abs = input.key?("absences") ? input["absences"] : input[:absences]
          parsed["absences"] = normalize_absences(abs) unless abs.nil?

          parsed
        end

        # Normalize the optional suggestions array into string-keyed hashes the Visitor
        # persists directly. Mirrors Gateway#normalize_suggestions (the per-adapter
        # duplication matches normalize_claims/normalize_confidence above).
        def normalize_suggestions(suggestions)
          Array(suggestions).map do |s|
            h = s.is_a?(Hash) ? s : {}
            {
              "proposed_key"  => h["proposed_key"]  || h[:proposed_key],
              "rationale"     => h["rationale"]     || h[:rationale],
              "example_value" => h.key?("example_value") ? h["example_value"] : h[:example_value]
            }.compact
          end
        end

        # Normalize the optional absences array (v0.46.1) into the {term, diagnosis, note}
        # shape the Visitor's absences_index reads. Mirrors Gateway#normalize_absences.
        def normalize_absences(absences)
          Array(absences).map do |a|
            h = a.is_a?(Hash) ? a : {}
            {
              "term"      => h["term"]      || h[:term],
              "diagnosis" => h["diagnosis"] || h[:diagnosis],
              "note"      => h.key?("note") ? h["note"] : h[:note]
            }.compact
          end
        end

        # Content blocks live at response.output.message.content (struct) or the
        # equivalent nested hash when a fake client returns plain hashes.
        def dig_content(response)
          message =
            if response.respond_to?(:output) && response.output
              response.output.respond_to?(:message) ? response.output.message : nil
            elsif response.is_a?(Hash)
              response.dig(:output, :message) || response.dig("output", "message")
            end
          return [] unless message

          content =
            if message.respond_to?(:content)
              message.content
            elsif message.is_a?(Hash)
              message[:content] || message["content"]
            end
          Array(content)
        end

        # Return the tool_use member of a content block, across struct/hash shapes.
        def tool_use_of(block)
          if block.respond_to?(:tool_use)
            block.tool_use
          elsif block.is_a?(Hash)
            block[:tool_use] || block["tool_use"]
          end
        end

        # The model-generated arguments on a tool_use member.
        def input_of(tool_use)
          if tool_use.respond_to?(:input)
            tool_use.input
          elsif tool_use.is_a?(Hash)
            tool_use[:input] || tool_use["input"]
          end
        end

        # Converse may surface tool input as a Hash (document type) or, defensively,
        # a JSON string. Normalize to a string-keyed Hash.
        def parse_input(input)
          case input
          when Hash   then input
          when String then (JSON.parse(input) rescue {})
          else {}
          end
        end

        def normalize_claims(claims)
          # Parity with Gateway: re-parse a stringified claims array when the model
          # double-encodes the array as a JSON string rather than returning it natively.
          # When the string is unparseable (malformed JSON), claims stays as-is and
          # extract_parsed raises ResponseFormatError rather than silently dropping claims.
          if claims.is_a?(String)
            parsed = (JSON.parse(claims) rescue nil)
            claims = parsed if parsed.is_a?(Array)
          end
          Array(claims).map do |c|
            h = c.is_a?(Hash) ? c : {}
            {
              "key"        => h["key"] || h[:key],
              "value"      => h.key?("value") ? h["value"] : h[:value],
              "confidence" => h["confidence"] || h[:confidence],
              "op"         => h["op"] || h[:op]
            }.compact
          end.reject { |h| h["key"].nil? }
        end

        def normalize_confidence(conf)
          conf.nil? ? 0.0 : conf.to_f
        end

        def extract_tokens(response)
          usage =
            if response.respond_to?(:usage)
              response.usage
            elsif response.is_a?(Hash)
              response[:usage] || response["usage"]
            end
          return {} unless usage

          {
            "input"  => usage_value(usage, :input_tokens),
            "output" => usage_value(usage, :output_tokens),
            "total"  => usage_value(usage, :total_tokens)
          }.compact
        end

        def usage_value(usage, key)
          if usage.respond_to?(key)
            usage.public_send(key)
          elsif usage.is_a?(Hash)
            usage[key] || usage[key.to_s]
          end
        end

        # Best-effort JSON-safe snapshot of the raw response for the Visit row.
        def raw_hash(response)
          if response.respond_to?(:to_h)
            response.to_h
          elsif response.is_a?(Hash)
            response
          else
            { "adapter" => "bedrock", "model_id" => @model_id }
          end
        rescue StandardError
          { "adapter" => "bedrock", "model_id" => @model_id }
        end
      end
    end
  end
end
