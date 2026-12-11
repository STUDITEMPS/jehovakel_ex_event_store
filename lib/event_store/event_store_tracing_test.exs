defmodule Shared.EventStoreTracingTest do
  use Support.EventStoreCase, async: false

  require OpenTelemetry.Tracer, as: Tracer
  require Record

  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))
  Record.defrecordp(:link, Record.extract(:link, from_lib: "opentelemetry/include/otel_span.hrl"))
  Record.defrecordp(:status, Record.extract(:status, from_lib: "opentelemetry_api/include/opentelemetry.hrl"))

  @event %Shared.EventTest.FakeEvent{}

  defmodule VerarbeitungsError do
    @moduledoc false
    defexception message: "Event konnte nicht verarbeitet werden"
  end

  defmodule TracingListener do
    @moduledoc false
    use Shared.EventStoreListener,
      subscription_key: "tracing_listener",
      event_store: JehovakelEx.EventStore

    def handle(_event, %{test_pid: test_pid, ergebnis: ergebnis}) do
      send(test_pid, {:verarbeitet, Tracer.current_span_ctx()})

      case ergebnis do
        :ok -> :ok
        :fehler -> {:error, :kaputt}
        :exception -> raise VerarbeitungsError
      end
    end

    def on_error(_error, _event, _metadata, _error_context), do: :skip
  end

  setup do
    :otel_simple_processor.set_exporter(:otel_exporter_pid, self())
    :ok
  end

  describe "Append" do
    setup :tracing_aktivieren

    test "schreibt den Trace-Kontext des aktuellen Spans in die Metadaten" do
      trace_id =
        Tracer.with_span "aufrufer" do
          append_event(@event, %{meta: "data"})
          OpenTelemetry.Span.hex_trace_id(Tracer.current_span_ctx())
        end

      assert [{@event, %{:meta => "data", "traceparent" => traceparent}}] = all_events()
      assert traceparent =~ trace_id
    end

    test "überschreibt einen aus einem anderen Event übernommenen Trace-Kontext" do
      alter_kontext = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"

      Tracer.with_span "aufrufer" do
        append_event(@event, %{"traceparent" => alter_kontext})
      end

      assert [{@event, %{"traceparent" => traceparent}}] = all_events()
      refute traceparent == alter_kontext
    end

    test "lässt die Metadaten ohne aktiven Span unverändert" do
      append_event(@event, %{meta: "data"})

      assert [{@event, metadata}] = all_events()
      refute Map.has_key?(metadata, "traceparent")
    end
  end

  test "ohne aktiviertes Tracing bleiben die Metadaten auch im Span unverändert" do
    refute JehovakelEx.EventStore.tracing?()

    Tracer.with_span "aufrufer" do
      append_event(@event, %{meta: "data"})
    end

    assert [{@event, metadata}] = all_events()
    refute Map.has_key?(metadata, "traceparent")
  end

  describe "Listener" do
    setup :tracing_aktivieren

    setup do
      start_supervised!(TracingListener)
      :ok
    end

    test "verarbeitet jedes Event in einem eigenen Trace mit Link auf den Span, der es angehängt hat" do
      aufrufer_span_ctx =
        Tracer.with_span "aufrufer" do
          append_event(@event, %{test_pid: self(), ergebnis: :ok, correlation_id: "korrelation-1"})
          Tracer.current_span_ctx()
        end

      assert_receive {:verarbeitet, listener_span_ctx}, 1_000
      refute OpenTelemetry.Span.trace_id(listener_span_ctx) == OpenTelemetry.Span.trace_id(aufrufer_span_ctx)

      assert_receive {:span, span(name: "process Shared.EventStoreTracingTest.TracingListener") = listener_span}, 1_000

      assert span(listener_span, :kind) == :consumer
      assert span(listener_span, :parent_span_id) == :undefined

      assert [link(trace_id: trace_id, span_id: span_id)] = :otel_links.list(span(listener_span, :links))
      assert trace_id == OpenTelemetry.Span.trace_id(aufrufer_span_ctx)
      assert span_id == OpenTelemetry.Span.span_id(aufrufer_span_ctx)

      assert %{
               "messaging.system": "eventstore",
               "messaging.operation.type": "process",
               "messaging.destination.subscription.name": "tracing_listener",
               "messaging.destination.name": "default",
               "messaging.message.conversation_id": "korrelation-1",
               "eventstore.event_type": "Elixir.Shared.EventTest.FakeEvent",
               "code.namespace": "Shared.EventStoreTracingTest.TracingListener"
             } = attributes = :otel_attributes.map(span(listener_span, :attributes))

      assert is_binary(attributes[:"messaging.message.id"])
      refute Map.has_key?(attributes, :"eventstore.listener.unbehandelt")
    end

    test "markiert den Span, wenn der Listener kein passendes handle hat" do
      append_event(@event, %{fuer_andere_listener: true})

      assert_receive {:span, span(name: "process Shared.EventStoreTracingTest.TracingListener") = listener_span}, 1_000
      assert %{"eventstore.listener.unbehandelt": true} = :otel_attributes.map(span(listener_span, :attributes))
    end

    test "verarbeitet Events ohne Trace-Kontext in einem eigenen Trace ohne Link" do
      append_event(@event, %{test_pid: self(), ergebnis: :ok})

      assert_receive {:span, span(name: "process Shared.EventStoreTracingTest.TracingListener") = listener_span}, 1_000
      assert [] = :otel_links.list(span(listener_span, :links))
    end

    test "markiert den Span bei einem Fehler-Tupel" do
      append_event(@event, %{test_pid: self(), ergebnis: :fehler})

      assert_receive {:span, span(name: "process Shared.EventStoreTracingTest.TracingListener") = listener_span}, 1_000
      assert status(code: :error, message: "error") = span(listener_span, :status)
      assert %{"error.type": "error"} = :otel_attributes.map(span(listener_span, :attributes))
    end

    test "markiert den Span bei einer Exception nur mit dem Fehlertyp" do
      append_event(@event, %{test_pid: self(), ergebnis: :exception})

      assert_receive {:span, span(name: "process Shared.EventStoreTracingTest.TracingListener") = listener_span}, 1_000

      assert status(code: :error, message: "Shared.EventStoreTracingTest.VerarbeitungsError") =
               span(listener_span, :status)
    end
  end

  test "ohne aktiviertes Tracing erzeugt der Listener keinen Span" do
    start_supervised!(TracingListener)

    append_event(@event, %{test_pid: self(), ergebnis: :ok})

    assert_receive {:verarbeitet, :undefined}, 1_000
    refute_receive {:span, span(name: "process Shared.EventStoreTracingTest.TracingListener")}, 300
  end

  defp tracing_aktivieren(_context) do
    config = Application.get_env(:jehovakel_ex_event_store, JehovakelEx.EventStore)
    Application.put_env(:jehovakel_ex_event_store, JehovakelEx.EventStore, Keyword.put(config, :tracing, true))
    on_exit(fn -> Application.put_env(:jehovakel_ex_event_store, JehovakelEx.EventStore, config) end)
  end
end
