defmodule Shared.EventStoreTracing do
  @moduledoc """
  OpenTelemetry-Tracing für den EventStore (opt-in über `use Shared.EventStore, tracing: true`
  oder `config :my_app, MyApp.EventStore, tracing: true`).

  - Beim Append wird der aktuelle Trace-Kontext als `"traceparent"`/`"tracestate"` in die Metadaten jedes Events
    geschrieben.
  - Ein `Shared.EventStoreListener` verarbeitet jedes Event in einem eigenen Trace (Root-Span, Kind `consumer`).
    Der Span verlinkt auf den Kontext aus den Metadaten, statt ihn als Eltern-Span zu übernehmen: Listener
    verarbeiten Events asynchron, teils viel später oder nach einem Replay. Das entspricht den
    OpenTelemetry-Messaging-Konventionen.
  """

  alias EventStore.RecordedEvent

  require OpenTelemetry.Tracer, as: Tracer

  @trace_kontext_keys ["traceparent", "tracestate"]

  @doc """
  Ob Tracing für `event_store` aktiv ist: `config :my_app, MyEventStore, tracing: true` überschreibt die Option
  `:tracing` von `use Shared.EventStore`.
  """
  @spec konfiguriert?(atom(), module(), boolean()) :: boolean()
  def konfiguriert?(otp_app, event_store, default) do
    otp_app |> Application.get_env(event_store, []) |> Keyword.get(:tracing, default)
  end

  @doc "Schreibt den aktuellen Trace-Kontext in die Metadaten. Ohne aktiven Span bleiben sie unverändert."
  @spec trace_kontext_hinzufuegen(map() | keyword()) :: map() | keyword()
  def trace_kontext_hinzufuegen(metadata) do
    case :otel_propagator_text_map.inject([]) do
      [] ->
        metadata

      trace_kontext ->
        # Map.put statt put_new: Handler übernehmen oft die Metadaten des auslösenden Events, der aktuelle Kontext gewinnt.
        Enum.reduce(trace_kontext, Map.new(metadata), fn {key, value}, acc -> Map.put(acc, key, value) end)
    end
  end

  @spec aktiv?(module() | nil) :: boolean()
  def aktiv?(nil), do: false

  def aktiv?(event_store) do
    Code.ensure_loaded?(event_store) and function_exported?(event_store, :tracing?, 0) and event_store.tracing?()
  end

  @doc """
  Führt `fun` in einem neuen Root-Span für das Event aus, wenn Tracing für den EventStore des Listeners aktiv ist.
  Gibt das Ergebnis von `fun` unverändert zurück, Exceptions und Throws werden weitergereicht.
  """
  @spec mit_listener_span(map(), RecordedEvent.t(), (-> result)) :: result when result: any()
  def mit_listener_span(%{event_store: event_store} = listener_state, %RecordedEvent{} = event, fun) do
    if aktiv?(event_store) do
      listener_span(listener_state, event, fun)
    else
      fun.()
    end
  end

  @doc """
  Markiert den Listener-Span, wenn nur der Fallback-`handle` des Listeners gegriffen hat. Listener abonnieren alle
  Streams, daher entsteht für jedes Event in jedem Listener ein Span; so lassen sich die leeren herausfiltern.
  """
  @spec als_unbehandelt_markieren() :: :ok
  def als_unbehandelt_markieren do
    Tracer.set_attribute(:"eventstore.listener.unbehandelt", true)
    :ok
  end

  defp listener_span(listener_state, event, fun) do
    token = OpenTelemetry.Ctx.attach(OpenTelemetry.Ctx.new())

    try do
      Tracer.with_span "process #{inspect(listener_state.name)}",
                       %{kind: :consumer, links: links(event), attributes: attribute(listener_state, event)} do
        ausfuehren(fun)
      end
    after
      OpenTelemetry.Ctx.detach(token)
    end
  end

  defp ausfuehren(fun) do
    case fun.() do
      {:error, reason} = result ->
        fehler_markieren(fehlertyp(reason))
        result

      result ->
        result
    end
  rescue
    exception ->
      fehler_markieren(fehlertyp(exception))
      reraise exception, __STACKTRACE__
  catch
    kind, reason ->
      fehler_markieren(Atom.to_string(kind))
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp links(%RecordedEvent{metadata: metadata}) when is_map(metadata) do
    carrier = metadata |> Map.take(@trace_kontext_keys) |> Enum.filter(fn {_key, value} -> is_binary(value) end)

    span_ctx =
      OpenTelemetry.Ctx.new()
      |> :otel_propagator_text_map.extract_to(carrier)
      |> Tracer.current_span_ctx()

    case OpenTelemetry.link(span_ctx) do
      :undefined -> []
      link -> [link]
    end
  end

  defp links(_event), do: []

  defp attribute(listener_state, %RecordedEvent{} = event) do
    Map.filter(
      %{
        "messaging.system": "eventstore",
        "messaging.operation.type": "process",
        "messaging.destination.subscription.name": listener_state[:subscription_key],
        "messaging.destination.name": event.stream_uuid,
        "messaging.message.id": event.event_id,
        "messaging.message.conversation_id": correlation_id(event),
        "eventstore.event_type": event.event_type,
        "code.namespace": inspect(listener_state.handler_module)
      },
      fn {_key, value} -> is_binary(value) end
    )
  end

  defp correlation_id(%RecordedEvent{correlation_id: correlation_id}) when is_binary(correlation_id), do: correlation_id

  defp correlation_id(%RecordedEvent{metadata: metadata}) when is_map(metadata) do
    Map.get(metadata, :correlation_id) || Map.get(metadata, "correlation_id")
  end

  defp correlation_id(_event), do: nil

  # Nur der Typ, nicht die Meldung: Fehlermeldungen enthalten oft Events mit Personendaten.
  defp fehlertyp(exception) when is_exception(exception), do: inspect(exception.__struct__)
  defp fehlertyp(_reason), do: "error"

  defp fehler_markieren(fehlertyp) do
    Tracer.set_attribute(:"error.type", fehlertyp)
    Tracer.set_status(:error, fehlertyp)
  end
end
