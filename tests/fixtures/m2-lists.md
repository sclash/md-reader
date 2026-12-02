# Lists

A tight bullet list right after a paragraph:
- one
- two, an item long enough to wrap onto a second line in the window this fixture is measured in, so the second line starts at the item's content edge, not under the bullet
- an item with `code` on its first line only, long enough to wrap onto a second line that has none, so its two line boxes differ in height
- three
  - nested: a circle
    - twice nested: a square
      - three times: still a square
  - back to a circle
- four

A loose bullet list:

- first paragraph of a loose item

  its second paragraph
- another loose item

* a new list, because the bullet character changed

1. one
2. two
3. three

Starting at nine, so the markers grow a digit:

9. nine
10. ten
11. eleven

Nested ordered lists switch to roman, then to alpha:

1. first
   1. roman one
   2. roman two
      1. alpha one
      2. alpha two
   3. roman three
2. second
   - a bullet inside an ordered list
     1. ordered inside both: alpha
   4000. past roman's range: decimal

- a bullet
  1. ordered inside a bullet: roman

0. starts at zero
1) a parenthesis delimiter starts a new list
123456789. a marker wider than the indent

A loose ordered list, whose innermost list starts at 26:

1. one

   1. roman one

      26. alpha z
      27. alpha aa

Task lists:

- [ ] unchecked
- [x] checked
- [ ] a task item long enough to wrap onto a second line in the window this fixture is measured in, so we see where its second line starts
  - [ ] a nested task
  - a plain nested bullet
- a plain item between tasks

1. [x] an ordered task

- [ ] a loose task

- [x] another loose task

Items holding other blocks:

- ### a heading in an item
- ###### a small heading: the marker's taller ascent pushes it down
- > a quote in an item
- ```
  a code block in an item
  ```
-
- the item above is empty
- - a list as the first thing in an item

> - a list in a quote
> - its second item
