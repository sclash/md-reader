# Mermaid sequence diagrams

Messages, activations, notes and the four block kinds.

```mermaid
sequenceDiagram
    autonumber
    participant A as Alice
    participant B as Bob
    actor C as Carol
    A->>B: Hello Bob
    B-->>A: Hi Alice
    A-)B: async call
    B--)A: async reply
    A->>+B: request
    B->>-A: response
    Note right of A: Alice note
    Note over A,B: Shared note
    loop Every minute
        A->>B: ping
    end
    alt Success
        B->>A: 200
    else Failure
        B->>A: 500
    end
    opt Optional
        A->>C: hey
    end
    par Parallel
        A->>B: one
    and
        A->>C: two
    end
```

Open arrows, an explicit activation, a self message, a cross and a bidirectional call:

```mermaid
sequenceDiagram
    participant Web
    participant API
    Note left of Web: client
    Web->API: open
    API-->Web: dotted open
    Web->>API: GET /items
    activate API
    API-->>Web: 200 OK
    deactivate API
    Web->>Web: retry
    Web<<->>API: sync
    Web-xAPI: abandoned
```
