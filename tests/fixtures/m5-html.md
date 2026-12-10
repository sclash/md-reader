# The HTML subset

Inline: <kbd>Ctrl</kbd>+<kbd>C</kbd>, H<sub>2</sub>O, x<sup>2</sup>, <b>bold</b>,
<i>italic</i>, <s>gone</s>, <ins>new</ins>, <code>a &lt; b</code> and a line<br>break.

<p align="center">
  <img src="assets/logo.png" width="16" height="16" alt="logo">
  centred text after an image
</p>

<div align="right">right-aligned <kbd>div</kbd></div>

<details>
<summary>Closed details</summary>

This paragraph is folded away.

</details>

<details open>
<summary>Open details</summary>

This paragraph is visible.

</details>

<table>
<thead>
<tr><th align="left">Name</th><th>Value</th></tr>
</thead>
<tbody>
<tr><td>alpha</td><td>1</td></tr>
<tr><td>beta</td><td align="right">2</td></tr>
</tbody>
</table>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAYAAACp8Z5+AAAAEklEQVR4nGP4z8DwHxkzkC4AADxAH+HggXe0AAAAAElFTkSuQmCC">
  <source media="(prefers-color-scheme: light)" srcset="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAYAAACp8Z5+AAAAEUlEQVR4nGNgYPj/HxWTLAAAHGAf4baQ7OcAAAAASUVORK5CYII=">
  <img src="assets/logo.png" alt="theme logo">
</picture>

<foo>Unknown tags keep their text.</foo>
