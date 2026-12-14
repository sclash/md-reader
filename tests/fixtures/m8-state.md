# Mermaid state diagrams

Start and end pseudo-states, labelled transitions and a direction.

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> Running : start
    Running --> Idle : stop
    Running --> Done : finish
    Done --> [*]
```

A description, a left-to-right layout and a note:

```mermaid
stateDiagram-v2
    direction LR
    state "Waiting for input" as Wait
    [*] --> Wait
    Wait --> Busy : submit
    Busy --> Wait : reset
    note right of Busy : keeps the queue moving
```
