# Math (M7 task 7a)

Inline atoms and spacing: $a + b = c$, $x \in \mathbb{R}$, $a \le b \ne c$, $f(x) \to \infty$.

Scripts: $x^2$, $x_i$, $x_i^2$, $e^{i\pi} + 1 = 0$, $\sum_{k=1}^{n} k = \frac{n(n+1)}{2}$.

Fractions: $\frac{1}{2}$, $\frac{a+b}{c-d}$, $\frac{\frac{1}{x}}{y}$.

Radicals: $\sqrt{2}$, $\sqrt[n]{x}$, $\sqrt{x^2 + y^2}$.

Delimiters: $\left( \frac{a}{b} \right)$, $\left[ \frac{1}{1-x} \right]$, $\left\{ x \right\}$.

Greek and alphabets: $\alpha \beta \Gamma \Delta$, $\mathbf{v} \cdot \mathbf{w}$, $\mathcal{L}$, $\mathbb{N} \subset \mathbb{Z}$.

Accents: $\hat{x}$, $\bar{y}$, $\vec{v}$, $\tilde{n}$, $\dot{x}$.

Text and operators: $f(x) = \text{if } x > 0$, $\operatorname{sinc}(x) = \frac{\sin x}{x}$.

Big operators in display:

$$\int_0^1 x^2 \, dx = \frac{1}{3}$$

$$
\sum_{i=1}^{n} i^3 = \left( \frac{n(n+1)}{2} \right)^2
$$

A fenced display block:

```math
\mathbb{R}^n \to \mathbb{R}^m, \quad x \mapsto A x
```

Environments (M7 task 7b):

$$\begin{pmatrix} a & b \\ c & d \end{pmatrix} \quad \begin{bmatrix} 1 & 0 \\ 0 & 1 \end{bmatrix} \quad \begin{vmatrix} x & y \\ z & w \end{vmatrix}$$

$$f(x) = \begin{cases} x & x \ge 0 \\ -x & x < 0 \end{cases}$$

$$\begin{aligned} f(x) &= x^2 + 1 \\ g(x) &= 2x \end{aligned} \qquad \begin{array}{c|cc} 1 & 2 & 3 \\ 4 & 5 & 6 \end{array}$$

Extras: $\overbrace{a+b}^{n}$, $\underbrace{x+y}_{m}$, $\stackrel{def}{=}$, $\boxed{E=mc^2}$, $\color{red}{x+y}$, $\textcolor{#36f}{z}$.

Macros: $\newcommand{\R}{\mathbb{R}} \R^n + \R^m$.

An expression the parser refuses renders as its source in the caution colour: $\unknown{x}$.

Escaped dollar: \$5 and \$10 are not math.
