# Mermaid flowcharts

A labelled decision, a dotted retry and a styled node.

```mermaid
flowchart TD
 A[Start] --> B{Is it?}
 B -->|Yes| C[OK]
 B -->|No| D[Retry]
 C --> E((Done))
 D --> E
 E -.-> C
 classDef hot fill:#ffe0e0,stroke:#c00000,color:#900000
 class B hot
```

An unsupported diagram shows its source:

```mermaid
sequenceDiagram
 Alice->>Bob: Hello
```

Every common flowchart shape:

```mermaid
flowchart LR
 R[Rect] --> O(Round)
 O --> S([Stadium])
 S --> D{Decision}
 D --> H{{Hexagon}}
 H --> P[/Parallelogram/]
 P --> Q[\Parallelogram alt\]
 Q --> T[/Trapezoid\]
 T --> U[\Trapezoid alt/]
 U --> C((Circle))
 C --> K[[Subroutine]]
 K --> Y[(Cylinder)]
 Y --> A>Asymmetric]
 A -.-> R
```
