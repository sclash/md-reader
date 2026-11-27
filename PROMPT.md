# Markdown Reader
The goal is build a markdown reader tool that renders markdown perfectly, similiarly to how markdown are rendered in Github gist. 
So math, code, tables, graphs, diagrams should all be rendered and eventually interacted with.
We'll have several design decision to make. 

- Which stack we use, what programming language?
- We have to prioritize efficiency, the render should be as fast as possible, the binary as small as possible.
- Is Zig a good decision?

# Must have

- If we're editing a markdown file while opened in pur program, every change must be rendered automatically and continously.
- We must be able to interact with everything using vim motions. Both for scrolling selecting etc.
- Allow for multiple documents open at the same time.
- Possibility to switch between dark/white mode. Default should be system.

# Misc
- You can use the high-perf-system skill

# Goal

The goal is to /brainstorm about this. Let's have clear what it is that we must build, and how. Let's set up an AGENTS.md file that we will use to do the  actual building.
