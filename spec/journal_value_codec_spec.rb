# frozen_string_literal: true

require 'spec_helper'
require 'restate/server'
require 'restate/testing'
require 'net/http'
require 'securerandom'
require 'json'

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

class CodecEcho < Restate::Service
  handler def echo(input)
    "echo:#{input}"
  end
end

class CodecCounter < Restate::VirtualObject
  handler def add(addend)
    count = (Restate.get('count') || 0) + addend
    Restate.set('count', count)
    count
  end
end

class CodecRunner < Restate::VirtualObject
  handler def step(input)
    Restate.set('last', input)
    doubled = Restate.run('double') { input * 2 }.await
    "#{Restate.get('last')}:#{doubled}"
  end
end

# Different bytes on every encode, like AES-GCM with a random IV.
class RandomPrefixCodec
  def encode(bytes)
    SecureRandom.random_bytes(4) + bytes.b
  end

  def decode(bytes)
    bytes.b.byteslice(4..)
  end
end

class CodecCaller < Restate::Service
  handler def fan_out(key)
    typed = Restate.service_call(CodecEcho, :echo, 'a').await
    raw = Restate.generic_call('CodecEcho', 'echo', JSON.generate('b')).await
    Restate.object_send(CodecCounter, :add, key, 7)
    total = Restate.object_call(CodecCounter, :add, key, 0).await
    "#{typed}|#{JSON.parse(raw)}|#{total}"
  end
end

class CodecCompleter < Restate::Workflow
  main def run(input)
    id, awakeable = Restate.awakeable
    Restate.resolve_awakeable(id, "awk:#{input}")
    Restate.resolve_promise('p', "promise:#{input}")
    [awakeable.await, Restate.promise('p'), Restate.peek_promise('p')].join('|')
  end
end

class CodecSignal < Restate::Service
  handler def ping(input)
    signal = Restate.signal('s')
    Restate.resolve_signal(Restate.request.id, 's', "sig:#{input}")
    signal.await
  end
end

# Exposes its awakeable ID through a shared handler, so a client outside
# Restate can resolve it.
class CodecWaiter < Restate::Workflow
  main def run(_input)
    id, awakeable = Restate.awakeable
    Restate.set('awakeable_id', id)
    awakeable.await
  end

  handler def awakeable_id
    Restate.get('awakeable_id')
  end
end

RSpec.describe 'journal value codec' do
  def post_raw(path, bytes)
    uri = URI("#{@harness.ingress_url}#{path}")
    req = Net::HTTP::Post.new(uri)
    req['Content-Type'] = 'application/json'
    req.body = bytes
    Net::HTTP.start(uri.hostname, uri.port, read_timeout: 30) { |http| http.request(req) }
  end

  def admin_query(sql)
    uri = URI("#{@harness.admin_url}/query")
    req = Net::HTTP::Post.new(uri)
    req['Content-Type'] = 'application/json'
    req['Accept'] = 'application/json'
    req.body = JSON.generate({ query: sql })
    res = Net::HTTP.start(uri.hostname, uri.port) { |http| http.request(req) }
    JSON.parse(res.body)['rows']
  end
  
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
      ep = described_class.new.journal_value_codec(-> { calls += 1; MagicCodec.new })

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
      expect(encoded).to eq(MagicCodec::PREFIX + '{"a":1}')
      expect(ctx.decode_journal_value(encoded)).to eq('{"a":1}')

      expect(ctx.decode_journal_value(nil)).to be_nil
      expect(ctx.encode_journal_value('')).to eq(MagicCodec::PREFIX)
      expect(ctx.decode_journal_value(MagicCodec::PREFIX)).to eq('')
    end
  end

  describe 'end-to-end', :harness do
    before(:all) do
      @harness = Restate::Testing::RestateTestHarness.new(
        CodecEcho, CodecCounter, CodecRunner, CodecCaller, CodecCompleter, CodecSignal, CodecWaiter,
        always_replay: true
      ) do |ep|
        ep.journal_value_codec(MagicCodec.new)
      end
      @harness.start
    end

    after(:all) { @harness&.stop }

    it 'decodes the input and encodes the output' do
      response = post_raw('/CodecEcho/echo', MagicCodec::PREFIX + '"hi"')
      expect(response.code).to eq('200')
      expect(response.body.b).to eq(MagicCodec::PREFIX + '"echo:hi"')
    end

    it 'encodes state on write and decodes it on read' do
      key = SecureRandom.hex(8)
      first = post_raw("/CodecCounter/#{key}/add", MagicCodec::PREFIX + '5')
      second = post_raw("/CodecCounter/#{key}/add", MagicCodec::PREFIX + '5')

      expect(first.body.b).to eq(MagicCodec::PREFIX + '5')
      expect(second.body.b).to eq(MagicCodec::PREFIX + '10')

      rows = admin_query("SELECT encode(value, 'hex') AS value_hex FROM state " \
                          "WHERE service_name = 'CodecCounter' AND service_key = '#{key}' AND key = 'count'")
      expect(rows.length).to eq(1)
      expect(rows.first['value_hex']).to eq('ca3130')
    end

    it 'encodes run results and decodes them on read' do
      response = post_raw("/CodecRunner/#{SecureRandom.hex(8)}/step", MagicCodec::PREFIX + '21')
      expect(response.code).to eq('200')
      expect(response.body.b).to eq(MagicCodec::PREFIX + '"21:42"')
    end

    it 'encodes call parameters and decodes call results' do
      key = SecureRandom.hex(8)
      response = post_raw('/CodecCaller/fan_out', MagicCodec::PREFIX + JSON.generate(key))
      expect(response.code).to eq('200')
      expect(response.body.b).to eq(MagicCodec::PREFIX + '"echo:a|echo:b|7"')
    end

    it 'encodes and decodes awakeable and promise values' do
      response = post_raw("/CodecCompleter/#{SecureRandom.hex(8)}/run", MagicCodec::PREFIX + '"x"')
      expect(response.code).to eq('200')
      expect(response.body.b).to eq(MagicCodec::PREFIX + '"awk:x|promise:x|promise:x"')
    end

    it 'encodes and decodes signal values' do
      response = post_raw('/CodecSignal/ping', MagicCodec::PREFIX + '"x"')
      expect(response.code).to eq('200')
      expect(response.body.b).to eq(MagicCodec::PREFIX + '"sig:x"')
    end

    it 'rejects input that was not encoded with a 400' do
      response = post_raw('/CodecEcho/echo', '"hi"')
      expect(response.code).to eq('400')
    end

    it 'encodes arguments and decodes results through the client' do
      client = Restate::Client.new(ingress_url: @harness.ingress_url, journal_value_codec: MagicCodec.new)
      expect(client.service(CodecEcho).echo('hi')).to eq('echo:hi')
      expect(client.object(CodecCounter, SecureRandom.hex(8)).add(3)).to eq(3)
    end

    it 'resolves awakeables through the client' do
      client = Restate::Client.new(ingress_url: @harness.ingress_url, journal_value_codec: MagicCodec.new)
      key = SecureRandom.hex(8)
      waiter = Thread.new { client.workflow(CodecWaiter, key).run(nil) }

      id = nil
      50.times do
        id = client.workflow(CodecWaiter, key).awakeable_id
        break if id

        sleep 0.1
      end
      expect(id).not_to be_nil

      client.resolve_awakeable(id, 'done')
      expect(waiter.value).to eq('done')
    end
  end

  describe 'end-to-end with a non-deterministic codec', :harness do
    before(:all) do
      @harness = Restate::Testing::RestateTestHarness.new(CodecRunner, CodecCompleter, CodecSignal, always_replay: true) do |ep|
        ep.journal_value_codec(RandomPrefixCodec.new)
      end
      @harness.start
    end

    after(:all) { @harness&.stop }

    it 'replays without a journal mismatch' do
      response = post_raw("/CodecRunner/#{SecureRandom.hex(8)}/step", SecureRandom.random_bytes(4) + '21')

      expect(response.code).to eq('200')
      expect(response.body.b.byteslice(4..)).to eq('"21:42"')
    end

    it 'replays awakeable and promise completions without a journal mismatch' do
      response = post_raw("/CodecCompleter/#{SecureRandom.hex(8)}/run", SecureRandom.random_bytes(4) + '"x"')
      expect(response.code).to eq('200')
      expect(response.body.b.byteslice(4..)).to eq('"awk:x|promise:x|promise:x"')
    end

    it 'replays signal completions without a journal mismatch' do
      skip 'shared-core ignores PayloadChecksDisabled for SendSignal (command_header_eq, sys_complete_signal)'
      response = post_raw('/CodecSignal/ping', SecureRandom.random_bytes(4) + '"x"')
      expect(response.code).to eq('200')
    end
  end
end