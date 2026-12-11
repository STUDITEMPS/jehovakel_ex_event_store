# Shared

**Jehovakel Library used with [Eventstore](https://github.com/commanded/eventstore)**

## Installation

If [available in Hex](https://hex.pm/docs/publish), the package can be installed
by adding `jehovakel_ex_event_store` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:jehovakel_ex_event_store, "~> 1.0.0", git: "https://github.com/STUDITEMPS/jehovakel_ex_event_store.git"}
  ]
end
```

Documentation can be generated with [ExDoc](https://github.com/elixir-lang/ex_doc)
and published on [HexDocs](https://hexdocs.pm). Once published, the docs can
be found at [https://hexdocs.pm/jehovakel_ex_event_store](https://hexdocs.pm/jehovakel_ex_event_store).


## Tracing (OpenTelemetry)

Opt-in pro EventStore:

```elixir
use Shared.EventStore, otp_app: :my_app, tracing: true
# oder zur Laufzeit/pro Umgebung:
config :my_app, MyApp.EventStore, tracing: true
```

Ist Tracing aktiv,

- schreibt `append_event` den aktuellen Trace-Kontext als `"traceparent"`/`"tracestate"` in die Metadaten jedes
  Events (nur wenn ein Span aktiv ist; ein aus einem älteren Event übernommener Kontext wird überschrieben),
- verarbeitet jeder `Shared.EventStoreListener` dieses EventStores jedes Event in einem **eigenen Trace**
  (`process <Listener>`, Kind `consumer`). Der Span verlinkt auf den Kontext aus den Metadaten (Span-Link statt
  Eltern-Span, nach den OpenTelemetry-Messaging-Konventionen). Jeder Retry ist ein eigener Span; bei Fehlern wird nur
  der Fehlertyp (`error.type`) gesetzt, nicht die Fehlermeldung.
- Listener abonnieren alle Streams, daher entsteht für jedes Event in jedem Listener ein Span. Greift nur der
  Fallback-`handle`, trägt der Span `eventstore.listener.unbehandelt: true` und lässt sich so herausfiltern.

Die Library hängt nur von `opentelemetry_api` ab; ohne konfiguriertes SDK passiert nichts.
