# Mermaid subgraphs and styles

Two subgraphs connected by an edge and an edge into a subgraph:

```mermaid
flowchart TB
  subgraph one
    A --> B
  end
  subgraph two
    C --> D
  end
  one --> two
  A --> D
```

A nested subgraph with a node outside, styled clusters and edges to the cluster:

```mermaid
flowchart TB
  subgraph outer
    A[Alpha] --> B[Beta]
    subgraph inner
      C[Gamma] --> D[Delta]
    end
    B --> C
  end
  E[Epsilon] --> outer
  E --> A
  style outer fill:#ffe0e0,stroke:#c00000,stroke-width:2px
  style inner fill:#e0f0ff,stroke:#0050c0
```

`classDef` defaults, comma-separated class names, opacity, dashed borders, bold labels and a
styled edge:

```mermaid
flowchart TD
  A[One] --> B[Two]
  A --> C[Three]
  classDef default fill:#eef,stroke:#336,color:#124
  classDef hot,alert fill:#ffe0e0,stroke:#c00000,stroke-width:2px,stroke-dasharray:4 3,font-weight:bold
  classDef fade fill:#f4f4f4,stroke:#999,fill-opacity:0.4,stroke-opacity:0.5
  class B hot
  class C fade
  style A fill:#e8ffe8,stroke:#2a7,stroke-dasharray:2 2
  linkStyle 0 stroke:#c00000,stroke-width:3px,stroke-dasharray:6 4
```
