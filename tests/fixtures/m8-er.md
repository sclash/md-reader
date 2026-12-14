# Mermaid ER diagrams

Three entities, two relationships and attribute keys.

```mermaid
erDiagram
    CUSTOMER ||--o{ ORDER : places
    ORDER ||--|{ LINE_ITEM : contains
    CUSTOMER {
        string name
        string custNumber PK
    }
    ORDER {
        int orderNumber PK
        date orderedAt
    }
    LINE_ITEM {
        int quantity
        float price
    }
```

A comment column, a left-to-right layout and a plain entity:

```mermaid
erDiagram
    direction LR
    CUSTOMER ||--o{ ORDER : places
    ORDER ||--|{ LINE_ITEM : contains
    A ||--|| B : link
    CUSTOMER {
        string name "the customer name"
        string custNumber PK
    }
    ORDER {
        int orderNumber PK
        date orderedAt
    }
    LINE_ITEM {
        int quantity
        float price
    }
    A {
        int id
    }
```
