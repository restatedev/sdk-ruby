# frozen_string_literal: true

require 'spec_helper'
require 'restate/server'

# Test codec: prefixes a marker byte, so encoded values are easy to spot
# and decoding something that was never encoded fails loudly.
class MagicCodec
  PREFIX = "\xCA".b

  def encode(bytes)
    PREFIX + bytes.b
  end

  def decode(bytes)
    raise ArgumentError, 'not encoded by MagicCodec' unless bytes.b.start_with?(PREFIX)

    bytes.b.byteslice(1..)
  end
end

def magic(bytes)
  MagicCodec.new.encode(bytes)
end

RSpec.describe 'journal value codec' do
  describe Restate::Endpoint do
    it 'resolves to nil when no codec is set' do
      expect(described_class.new.resolve_journal_value_codec).to be_nil
    end

    it 'accepts a codec instance, via the builder and via Restate.endpoint' do
      codec = MagicCodec.new
      ep = described_class.new
      expect(ep.journal_value_codec(codec)).to be(ep)
      expect(ep.resolve_journal_value_codec).to be(codec)

      expect(Restate.endpoint(journal_value_codec: codec).resolve_journal_value_codec).to be(codec)
    end

    it 'calls a provider once and caches the codec' do
      calls = 0
      ep = described_class.new.journal_value_codec(lambda {
        calls += 1
        MagicCodec.new
      })

      first = ep.resolve_journal_value_codec
      expect(ep.resolve_journal_value_codec).to be(first)
      expect(calls).to eq(1)
    end

    it 'uses a new codec set after the first one was resolved' do
      ep = described_class.new.journal_value_codec(MagicCodec.new)
      ep.resolve_journal_value_codec

      replacement = MagicCodec.new
      ep.journal_value_codec(replacement)
      expect(ep.resolve_journal_value_codec).to be(replacement)
    end

    it 'rejects a source that is neither a codec nor a callable' do
      expect { described_class.new.journal_value_codec(Object.new) }.to raise_error(ArgumentError)
    end

    it 'rejects a provider that does not return a codec' do
      ep = described_class.new.journal_value_codec(-> { Object.new })
      expect { ep.resolve_journal_value_codec }.to raise_error(ArgumentError)
    end
  end

  describe Restate::Server::Context do
    def build_context(codec)
      described_class.new(vm: nil, handler: nil, invocation: nil, send_output: nil, input_queue: nil,
                          journal_value_codec: codec)
    end

    it 'passes values through unchanged when no codec is set' do
      ctx = build_context(nil)
      expect(ctx.encode_journal_value('{"a":1}')).to eq('{"a":1}')
      expect(ctx.decode_journal_value('{"a":1}')).to eq('{"a":1}')
    end

    it 'round-trips values, skips nil, and encodes empty bytes' do
      ctx = build_context(MagicCodec.new)

      encoded = ctx.encode_journal_value('{"a":1}')
      expect(encoded).to eq(magic('{"a":1}'))
      expect(ctx.decode_journal_value(encoded)).to eq('{"a":1}')

      expect(ctx.decode_journal_value(nil)).to be_nil
      expect(ctx.encode_journal_value('')).to eq(MagicCodec::PREFIX)
      expect(ctx.decode_journal_value(MagicCodec::PREFIX)).to eq('')
    end

    describe 'with a VM' do
      let(:vm) { instance_double(Restate::VMWrapper) }
      let(:handler) { double(service_tag: double(kind: 'service'), kind: nil) }

      def build_context(input = nil)
        described_class.new(vm: vm, handler: handler, invocation: double(input_buffer: input), send_output: nil,
                            input_queue: nil, journal_value_codec: MagicCodec.new)
      end

      it 'decodes the handler input and encodes its output' do
        expect(Restate).to receive(:invoke_handler).with(hash_including(in_buffer: '"hi"')).and_return('"out"')
        expect(vm).to receive(:sys_write_output_success).with(magic('"out"'))
        expect(vm).to receive(:sys_end)

        build_context(magic('"hi"')).enter
      end

      it 'fails with 400 without running the handler when the input cannot be decoded' do
        expect(Restate).not_to receive(:invoke_handler)
        expect(vm).to receive(:sys_write_output_failure).with(have_attributes(code: 400))
        expect(vm).to receive(:sys_end)

        build_context('"hi"').enter
      end

      it 'encodes state on set and decodes it on get' do
        expect(vm).to receive(:sys_set_state).with('count', magic('1'))
        build_context.set('count', 1)

        allow(vm).to receive_messages(sys_get_state: 7, is_completed: true, take_notification: magic('42'))
        expect(build_context.get('count')).to eq(42)
      end
    end
  end

  describe Restate::Client do
    let(:requests) { [] }

    before do
      http = double
      allow(http).to receive(:request) do |request|
        requests << request
        body = request.path.start_with?('/restate/awakeables/') ? '' : magic('"res"')
        Net::HTTPOK.new('1.1', '200', 'OK').tap { |r| allow(r).to receive(:body).and_return(body) }
      end
      allow(Net::HTTP).to receive(:start) { |*_args, **_opts, &block| block.call(http) }
    end

    it 'encodes request bodies and decodes responses' do
      client = described_class.new(journal_value_codec: MagicCodec.new)

      expect(client.service('Greeter').greet('x')).to eq('res')
      expect(requests.last.body).to eq(magic('"x"'))
    end

    it 'encodes awakeable resolutions but not rejections' do
      client = described_class.new(journal_value_codec: MagicCodec.new)

      client.resolve_awakeable('id', 1)
      expect(requests.last.body).to eq(magic('1'))

      client.reject_awakeable('id', 'boom')
      expect(requests.last.body).not_to start_with(MagicCodec::PREFIX)
    end
  end
end
