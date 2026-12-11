# Syntax highlighting

GitHub's prettylights classes, one block per grammar the dev shell ships (M6 exit).

## zig

```zig
const std = @import("std");

pub fn main() !void {
    // Comment
    const answer: u32 = 42;
    std.debug.print("answer = {d}\n", .{answer});
}
```

## c

```c
#include <stdio.h>

int main(void) {
    /* comment */
    const unsigned answer = 42;
    printf("answer = %u\n", answer);
    return 0;
}
```

## rust

```rust
use std::fmt;

pub struct Answer(u32);

fn main() {
    let answer = 42;
    println!("answer = {answer}");
}
```

## python

```python
import math


def answer() -> int:
    # comment
    return int(math.sqrt(1764))


print(f"answer = {answer()}")
```

## javascript

```javascript
const answer = 42;

function greet(name) {
  // comment
  return `hello ${name}, answer = ${answer}`;
}
```

## typescript

```typescript
interface Greeting {
  name: string;
  answer: number;
}

const greet = (g: Greeting): string => `hello ${g.name}: ${g.answer}`;
```

## bash

```bash
#!/usr/bin/env bash
set -euo pipefail

message="answer = 42"
echo "$message" | tr a-z A-Z
```

## json

```json
{
  "name": "mdr",
  "answer": 42,
  "tags": ["markdown", "zig"],
  "private": false
}
```

## yaml

```yaml
name: mdr
answer: 42
tags:
  - markdown
  - zig
private: false
```

## toml

```toml
name = "mdr"
answer = 42
tags = ["markdown", "zig"]
private = false
```

## lua

```lua
local answer = 42

local function greet(name)
  -- comment
  return string.format("hello %s: %d", name, answer)
end
```

## go

```go
package main

import "fmt"

func main() {
	answer := 42
	fmt.Printf("answer = %d\n", answer)
}
```

## diff

```diff
diff --git a/answer.txt b/answer.txt
index 1111111..2222222 100644
--- a/answer.txt
+++ b/answer.txt
@@ -1,2 +1,2 @@
-answer = 41
+answer = 42
 unchanged
```

## no grammar

```haskell
answer :: Int
answer = 42
```
