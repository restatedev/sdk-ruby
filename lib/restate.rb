# typed: true
# frozen_string_literal: true

require_relative 'restate/version'
require_relative 'restate/errors'
require_relative 'restate/serde'
require_relative 'restate/vm'
require_relative 'restate/context'
require_relative 'restate/handler'
require_relative 'restate/service_dsl'
require_relative 'restate/service'
require_relative 'restate/virtual_object'
require_relative 'restate/workflow'
require_relative 'restate/durable_future'
require_relative 'restate/discovery'
require_relative 'restate/endpoint'
require_relative 'restate/service_proxy'
require_relative 'restate/config'
require_relative 'restate/client'
require_relative 'restate/middleware/deadlock_detection'
require_relative 'restate/railtie' if defined?(Rails::Railtie)

# Restate Ruby SDK — build resilient applications with durable execution.
#
# All handler-facing operations are available as module methods on +Restate+.
# Inside a handler, call +Restate.run_sync+, +Restate.sleep+, +Restate.get+,
# etc. directly — no context parameter needed.
#
# The context is stored in +Thread.current[]+ (fiber-scoped in Ruby 3.0+).
# We intentionally use +Thread.current[]+ rather than +Fiber[]+ (Ruby 3.2+)
# because +Thread.current[]+ is NOT inherited by child fibers, which prevents
# accidental context leaks when Async spawns child tasks for run blocks.
module Restate # rubocop:disable Metrics/ModuleLength
  module_function

  # Create an endpoint, optionally binding services.
  # Returns an Endpoint that can be further configured before calling +.app+.
  #
  # @param services [Array<Class>] service classes or instances to bind
  # @param protocol [String, nil] +'bidi'+ or +'request_response'+ to force a protocol;
  #   nil detects it from the HTTP version of each request
  # @param identity_keys [Array<String>, nil] Restate public keys (+publickeyv1_...+)
  #   used to verify that requests come from your Restate server
  # @param journal_value_codec [#encode, #decode, #call, nil] see {Endpoint#journal_value_codec}
  #
  # @return [Endpoint]
  def endpoint(*services, protocol: nil, identity_keys: nil, journal_value_codec: nil)
    ep = Endpoint.new
    ep.streaming_protocol if protocol == 'bidi'
    ep.request_response_protocol if protocol == 'request_response'
    services.each { |s| ep.bind(s) }
    identity_keys&.each { |k| ep.identity_key(k) }
    ep.journal_value_codec(journal_value_codec) if journal_value_codec
    ep
  end

  # ── Global configuration ──

  # Configure the SDK globally. Settings are used by +Restate.client+.
  #
  # @example
  #   Restate.configure do |c|
  #     c.ingress_url = "http://localhost:8080"
  #     c.admin_url   = "http://localhost:9070"
  #   end
  def configure(&)
    yield config
  end

  # Returns the global configuration. Creates a default one on first access.
  def config
    @config = nil unless defined?(@config)
    @config ||= Config.new
  end

  # Returns a pre-configured Client using the global +config+.
  # Creates a new Client on each call (stateless — safe to discard).
  #
  # @example
  #   Restate.client.service(Greeter).greet("World")
  #   Restate.client.resolve_awakeable(id, payload)
  #   Restate.client.create_deployment("http://localhost:9080")
  def client
    cfg = config
    Client.new(ingress_url: cfg.ingress_url, admin_url: cfg.admin_url,
               ingress_headers: resolve_headers(cfg.ingress_headers),
               admin_headers: resolve_headers(cfg.admin_headers),
               journal_value_codec: cfg.journal_value_codec)
  end

  # @!visibility private
  def resolve_headers(headers)
    headers.respond_to?(:call) ? headers.call : headers
  end

  # ── Context accessor (internal) ──

  # @!visibility private
  def fetch_context!(service_kind: nil, handler_kind: nil) # rubocop:disable Metrics
    ctx = Thread.current[:restate_context]
    unless ctx
      Kernel.raise 'Not inside a Restate handler. ' \
                   'Restate.* methods can only be called during handler execution.'
    end

    if service_kind
      actual_service = Thread.current[:restate_service_kind]
      unless actual_service == service_kind
        Kernel.raise "Expected a #{service_kind} handler, but current handler is #{actual_service || 'unknown'}."
      end
    end

    if handler_kind
      actual_handler = Thread.current[:restate_handler_kind]
      unless actual_handler == handler_kind
        Kernel.raise "Expected a #{handler_kind} handler, but current handler kind is #{actual_handler || 'unknown'}."
      end
    end

    ctx
  end

  # ── Durable execution ──

  # Execute a durable side effect. The block runs at most once; the result
  # is journaled and replayed on retries. Returns a DurableFuture.
  def run(name, serde: JsonSerde, retry_policy: nil, background: false, &action)
    fetch_context!.run(name, serde: serde, retry_policy: retry_policy, background: background, &action)
  end

  # Convenience shortcut for +run(...).await+. Returns the result directly.
  def run_sync(name, serde: JsonSerde, retry_policy: nil, background: false, &action)
    fetch_context!.run_sync(name, serde: serde, retry_policy: retry_policy, background: background, &action)
  end

  # Durable timer that survives handler restarts.
  def sleep(seconds)
    fetch_context!.sleep(seconds)
  end

  # ── State operations (VirtualObject / Workflow) ──

  # Durably retrieve a state entry. Returns nil if unset.
  def get(name, serde: JsonSerde)
    fetch_context!.get(name, serde: serde)
  end

  # Durably retrieve a state entry, returning a DurableFuture instead of blocking.
  def get_async(name, serde: JsonSerde)
    fetch_context!.get_async(name, serde: serde)
  end

  # Durably set a state entry.
  def set(name, value, serde: JsonSerde)
    fetch_context!.set(name, value, serde: serde)
  end

  # Durably remove a single state entry.
  def clear(name)
    fetch_context!.clear(name)
  end

  # Durably remove all state entries.
  def clear_all
    fetch_context!.clear_all
  end

  # List all state entry names.
  def state_keys
    fetch_context!.state_keys
  end

  # List all state entry names, returning a DurableFuture.
  def state_keys_async
    fetch_context!.state_keys_async
  end

  # ── Service communication ──

  # Durably call a handler on a Restate service.
  def service_call(service, handler, arg, key: nil, idempotency_key: nil, headers: nil,
                   input_serde: NOT_SET, output_serde: NOT_SET)
    ctx = fetch_context!
    ctx.service_call(service, handler, arg, key: key, idempotency_key: idempotency_key,
                                            headers: headers, input_serde: input_serde, output_serde: output_serde)
  end

  # Fire-and-forget send to a Restate service handler.
  def service_send(service, handler, arg, key: nil, delay: nil, idempotency_key: nil,
                   headers: nil, input_serde: NOT_SET)
    ctx = fetch_context!
    ctx.service_send(service, handler, arg, key: key, delay: delay, idempotency_key: idempotency_key,
                                            headers: headers, input_serde: input_serde)
  end

  # Durably call a handler on a Restate virtual object.
  def object_call(service, handler, key, arg, idempotency_key: nil, headers: nil,
                  input_serde: NOT_SET, output_serde: NOT_SET)
    ctx = fetch_context!
    ctx.object_call(service, handler, key, arg, idempotency_key: idempotency_key,
                                                headers: headers, input_serde: input_serde, output_serde: output_serde)
  end

  # Fire-and-forget send to a Restate virtual object handler.
  def object_send(service, handler, key, arg, delay: nil, idempotency_key: nil,
                  headers: nil, input_serde: NOT_SET)
    ctx = fetch_context!
    ctx.object_send(service, handler, key, arg, delay: delay, idempotency_key: idempotency_key,
                                                headers: headers, input_serde: input_serde)
  end

  # Durably call a handler on a Restate workflow.
  def workflow_call(service, handler, key, arg, idempotency_key: nil, headers: nil,
                    input_serde: NOT_SET, output_serde: NOT_SET)
    ctx = fetch_context!
    ctx.workflow_call(service, handler, key, arg,
                      idempotency_key: idempotency_key, headers: headers,
                      input_serde: input_serde, output_serde: output_serde)
  end

  # Fire-and-forget send to a Restate workflow handler.
  def workflow_send(service, handler, key, arg, delay: nil, idempotency_key: nil,
                    headers: nil, input_serde: NOT_SET)
    ctx = fetch_context!
    ctx.workflow_send(service, handler, key, arg, delay: delay, idempotency_key: idempotency_key,
                                                  headers: headers, input_serde: input_serde)
  end

  # Durably call a handler using raw bytes (no serialization).
  def generic_call(service, handler, arg, key: nil, idempotency_key: nil, headers: nil,
                   scope: nil, limit_key: nil)
    fetch_context!.generic_call(service, handler, arg, key: key, idempotency_key: idempotency_key,
                                                       headers: headers, scope: scope, limit_key: limit_key)
  end

  # Fire-and-forget send using raw bytes (no serialization).
  def generic_send(service, handler, arg, key: nil, delay: nil, idempotency_key: nil, headers: nil,
                   scope: nil, limit_key: nil)
    fetch_context!.generic_send(service, handler, arg, key: key, delay: delay,
                                                       idempotency_key: idempotency_key, headers: headers,
                                                       scope: scope, limit_key: limit_key)
  end

  # Returns a +ScopedContext+ that routes all outgoing calls within the given scope.
  # See {Restate::Context#scope} for the full semantics and constraints.
  #
  # @example
  #   Restate.scope("tenant1").service_call(Greeter, :greet, "World", limit_key: "tenant1/user42")
  def scope(scope)
    fetch_context!.scope(scope)
  end

  # ── Awakeables ──

  # Create an awakeable for external callbacks. Returns [awakeable_id, DurableFuture].
  def awakeable(serde: JsonSerde)
    fetch_context!.awakeable(serde: serde)
  end

  # Resolve an awakeable with a success value.
  def resolve_awakeable(awakeable_id, payload, serde: JsonSerde)
    fetch_context!.resolve_awakeable(awakeable_id, payload, serde: serde)
  end

  # Reject an awakeable with a terminal failure.
  def reject_awakeable(awakeable_id, message, code: 500)
    fetch_context!.reject_awakeable(awakeable_id, message, code: code)
  end

  # ── Signals ──

  # Wait for a named signal addressed to this invocation. Returns a DurableFuture.
  def signal(name, serde: JsonSerde)
    fetch_context!.signal(name, serde: serde)
  end

  # Send a success value to a named signal on another invocation.
  def resolve_signal(invocation_id, name, payload, serde: JsonSerde)
    fetch_context!.resolve_signal(invocation_id, name, payload, serde: serde)
  end

  # Send a terminal failure to a named signal on another invocation.
  def reject_signal(invocation_id, name, message, code: 500)
    fetch_context!.reject_signal(invocation_id, name, message, code: code)
  end

  # ── Promises (Workflow only) ──

  # Get a durable promise value, blocking until resolved.
  def promise(name, serde: JsonSerde)
    fetch_context!.promise(name, serde: serde)
  end

  # Peek at a durable promise without blocking. Returns nil if not yet resolved.
  def peek_promise(name, serde: JsonSerde)
    fetch_context!.peek_promise(name, serde: serde)
  end

  # Resolve a durable promise with a value.
  def resolve_promise(name, payload, serde: JsonSerde)
    fetch_context!.resolve_promise(name, payload, serde: serde)
  end

  # Reject a durable promise with a terminal failure.
  def reject_promise(name, message, code: 500)
    fetch_context!.reject_promise(name, message, code: code)
  end

  # ── Futures ──

  # Wait until any of the given futures completes. Returns [completed, remaining].
  def wait_any(*futures)
    fetch_context!.wait_any(*futures)
  end

  # Wait for every future to complete and return their values in input order.
  # Short-circuits on the first +TerminalError+. Accepts either splat futures or
  # a single Array. Semantics match JS +Promise.all+.
  def all(*futures)
    fetch_context!.all(*futures)
  end

  # Wait for the first future to settle and return its value. Raises if the
  # winning future failed. Accepts either splat futures or a single Array.
  # Semantics match JS +Promise.race+.
  def race(*futures)
    fetch_context!.race(*futures)
  end

  # Wait for the first successful future and return its value. Raises only if
  # every future failed terminally. Accepts splat or single Array.
  # Semantics match JS +Promise.any+.
  def any(*futures)
    fetch_context!.any(*futures)
  end

  # Wait for every future to settle. Returns an Array of outcome descriptors
  # (+{status: :fulfilled, value: ...}+ or +{status: :rejected, reason: ...}+),
  # in input order. Semantics match JS +Promise.allSettled+.
  def all_settled(*futures)
    fetch_context!.all_settled(*futures)
  end

  # ── Request metadata ──

  # Returns metadata about the current invocation (id, headers, raw body).
  def request
    fetch_context!.request
  end

  # Returns the key for this virtual object or workflow invocation.
  def key
    fetch_context!.key
  end

  # ── Invocation control ──

  # Request cancellation of another invocation.
  def cancel_invocation(invocation_id)
    fetch_context!.cancel_invocation(invocation_id)
  end
end
