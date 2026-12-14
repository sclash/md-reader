# Mermaid class diagrams

Classes with members, methods, annotations and all the relation marks.

```mermaid
classDiagram
    class Animal {
        +String name
        +int age
        +makeSound() void
    }
    class Dog {
        +String breed
        +bark()
    }
    class Cat
    Animal <|-- Dog
    Animal <|-- Cat
    Dog *-- Tail : has
    Animal o-- Food : eats
    Cat "1" -- "many" Dog : chases
    note for Cat "independent"
```

Interface realisation, an abstract annotation and the shared member names:

```mermaid
classDiagram
    direction TB
    class Shape {
        <<interface>>
        +area() double
    }
    class Point {
        +int x
        +int y
    }
    class Named {
        <<abstract>>
    }
    Shape <|.. Point
    Named <|-- Point
```

A lollipop, a dependency, a composition at the far end and a `classDef` style:

```mermaid
classDiagram
    class Service {
        +run()
    }
    class Plugin {
        +start()
    }
    class Cache {
        +get()
    }
    Service ()-- Plugin : implements
    Service ..> Cache : uses
    Cache --* Plugin : owns
    classDef hot fill:#ffe0e0,stroke:#c00000,color:#900000
    class Service:::hot
```
