# README corpus (M5 exit)

33 real READMEs, stored verbatim from the commits in `MANIFEST.tsv`, with the local images
each one references. `zig build corpus` loads every one, decodes its images, lays it out and
builds the production draw list for every viewport band (see DESIGN §16 and ADR-072).

The files are test inputs, not shipped code. Each README and image stays under its own
repository's license; `MANIFEST.tsv` records the SPDX expression GitHub reports at the pinned
commit. `SHA256SUMS` pins every byte; `tools/fetch_corpus.sh --check` verifies it offline.

| Slug | Repository at the pinned commit | License | README | Files | Bytes |
|---|---|---|---|---|---|
| `rust-lang-rust` | [rust-lang/rust@e25a27c333ec](https://github.com/rust-lang/rust/tree/e25a27c333ec51e8c440bb867f8f2995dcca69c3) | Apache-2.0 OR MIT | `README.md` | 1 | 3,304 |
| `golang-go` | [golang/go@421572883068](https://github.com/golang/go/tree/42157288306830e87cfaf2caeee8fb96422097c1) | BSD-3-Clause | `README.md` | 1 | 1,454 |
| `python-cpython` | [python/cpython@42272183fc27](https://github.com/python/cpython/tree/42272183fc27d9aee93fbc4bb0aadca07c660e54) | PSF-2.0 | `README.md` | 1 | 8,920 |
| `nodejs-node` | [nodejs/node@9d803ec1fbd2](https://github.com/nodejs/node/tree/9d803ec1fbd2a9b31b1e5faf19f7eb3e4a468153) | MIT | `README.md` | 1 | 43,404 |
| `microsoft-typescript` | [microsoft/TypeScript@c567069899ac](https://github.com/microsoft/TypeScript/tree/c567069899acb5d37eaa07276a17f281f8004210) | Apache-2.0 | `README.md` | 1 | 2,790 |
| `facebook-react` | [facebook/react@b5cdbc463b4b](https://github.com/facebook/react/tree/b5cdbc463b4b45680bad4fec214bf58ccad2323d) | MIT | `README.md` | 1 | 5,296 |
| `vuejs-core` | [vuejs/core@c38f697f1784](https://github.com/vuejs/core/tree/c38f697f17840716c2ce6cdaba26ed7853b1c1e3) | MIT | `README.md` | 1 | 2,741 |
| `sveltejs-svelte` | [sveltejs/svelte@96f318c31ff3](https://github.com/sveltejs/svelte/tree/96f318c31ff3dbc8f75c3c55e38f12de07937e94) | MIT | `README.md` | 3 | 206,392 |
| `denoland-deno` | [denoland/deno@cb3de5974399](https://github.com/denoland/deno/tree/cb3de597439915974e871b95285fd6cda32e8b79) | MIT | `README.md` | 1 | 3,807 |
| `oven-sh-bun` | [oven-sh/bun@fdefac45188d](https://github.com/oven-sh/bun/tree/fdefac45188dcaa74f733f3a967f08578d000f5d) | MIT | `README.md` | 1 | 26,268 |
| `tauri-apps-tauri` | [tauri-apps/tauri@d44c1e4440a2](https://github.com/tauri-apps/tauri/tree/d44c1e4440a2ba216beeeae1e67b9ace241ba6f6) | Apache-2.0 OR MIT | `README.md` | 3 | 77,279 |
| `vercel-next-js` | [vercel/next.js@f5914ad61ab6](https://github.com/vercel/next.js/tree/f5914ad61ab630969cbd42e6abd9bfd3b1300e31) | MIT | `README.md` | 1 | 3,105 |
| `tailwindlabs-tailwindcss` | [tailwindlabs/tailwindcss@4a74dde2ee97](https://github.com/tailwindlabs/tailwindcss/tree/4a74dde2ee972de7f58548ac6f8b626ffc19f002) | MIT | `README.md` | 1 | 1,838 |
| `vitejs-vite` | [vitejs/vite@38cc8c97838c](https://github.com/vitejs/vite/tree/38cc8c97838c2744e3052dbf999025d40243f13b) | MIT | `README.md` | 1 | 3,416 |
| `kubernetes-kubernetes` | [kubernetes/kubernetes@b63bb470f728](https://github.com/kubernetes/kubernetes/tree/b63bb470f728d1215ebf2aa9c11c91ca3cdcd210) | Apache-2.0 | `README.md` | 1 | 4,236 |
| `home-assistant-core` | [home-assistant/core@b308f3d04155](https://github.com/home-assistant/core/tree/b308f3d041552f63123cce42c568dce9bb369a67) | Apache-2.0 | `README.md` | 1 | 1,964 |
| `pallets-flask` | [pallets/flask@49943b5a9441](https://github.com/pallets/flask/tree/49943b5a94413a530761350f04e896f76e8d620e) | BSD-3-Clause | `README.md` | 1 | 1,639 |
| `withastro-astro` | [withastro/astro@3a15f7f0e0aa](https://github.com/withastro/astro/tree/3a15f7f0e0aa239b7aefdc9b4e7936370d321a51) | MIT | `README.md` | 2 | 169,324 |
| `supabase-supabase` | [supabase/supabase@585a79191338](https://github.com/supabase/supabase/tree/585a79191338622959a8b1f50b485223d4e794d8) | Apache-2.0 | `README.md` | 4 | 47,947 |
| `microsoft-vscode` | [microsoft/vscode@d9a8d0b4e17e](https://github.com/microsoft/vscode/tree/d9a8d0b4e17efa8160a3a48c8b121ddc8ec45f5d) | MIT | `README.md` | 1 | 6,728 |
| `llvm-llvm-project` | [llvm/llvm-project@9948453a2a28](https://github.com/llvm/llvm-project/tree/9948453a2a28c48e323a93ee12339eeaacd53026) | Apache-2.0 WITH LLVM-exception | `README.md` | 1 | 2,255 |
| `openssl-openssl` | [openssl/openssl@ce7055a506da](https://github.com/openssl/openssl/tree/ce7055a506da36e7f5902d23eddd859d26f09056) | Apache-2.0 | `README.md` | 2 | 13,364 |
| `curl-curl` | [curl/curl@1c4b6822f358](https://github.com/curl/curl/tree/1c4b6822f358cf3b385cbfa6943bec7329dd80b4) | curl | `README.md` | 1 | 2,068 |
| `burntsushi-ripgrep` | [BurntSushi/ripgrep@3e85c6c148fd](https://github.com/BurntSushi/ripgrep/tree/3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f) | Unlicense OR MIT | `README.md` | 1 | 21,517 |
| `nixos-nixpkgs` | [NixOS/nixpkgs@447f4bb3975b](https://github.com/NixOS/nixpkgs/tree/447f4bb3975b5e0fa2984b432625785fce0af481) | MIT | `README.md` | 1 | 5,067 |
| `jqlang-jq` | [jqlang/jq@2fea8e4358d4](https://github.com/jqlang/jq/tree/2fea8e4358d4ec3b126d2ee427149da66280648a) | MIT | `README.md` | 1 | 2,684 |
| `godotengine-godot` | [godotengine/godot@b05456ca643b](https://github.com/godotengine/godot/tree/b05456ca643b6c2cff572a2e25b95a94de5a6b51) | MIT | `README.md` | 2 | 21,097 |
| `tmux-tmux` | [tmux/tmux@b2e969c48666](https://github.com/tmux/tmux/tree/b2e969c4866688682bcf935524476e3e4c4d75a5) | ISC | `.github/README.md` | 1 | 2,897 |
| `traefik-traefik` | [traefik/traefik@6b49c6ccf774](https://github.com/traefik/traefik/tree/6b49c6ccf77487cdbf05b3ff225d0b0721797d50) | MIT | `README.md` | 5 | 1,363,049 |
| `caddyserver-caddy` | [caddyserver/caddy@23ef0d17ecbf](https://github.com/caddyserver/caddy/tree/23ef0d17ecbf79da414e48e2918886d4d1356d34) | Apache-2.0 | `README.md` | 1 | 12,661 |
| `prisma-prisma` | [prisma/prisma@c0b7668b513e](https://github.com/prisma/prisma/tree/c0b7668b513e83ca13d829ec2d22eb0ab5aa5327) | Apache-2.0 | `README.md` | 2 | 711,737 |
| `hoppscotch-hoppscotch` | [hoppscotch/hoppscotch@f690151d3f26](https://github.com/hoppscotch/hoppscotch/tree/f690151d3f262c97305f87ddf141c6c39699b21e) | MIT | `README.md` | 3 | 774,613 |
| `postgres-postgres` | [postgres/postgres@a5dafd064aab](https://github.com/postgres/postgres/tree/a5dafd064aab96d46c55ddaea2b9ce84cadd770e) | PostgreSQL | `README.md` | 1 | 989 |

Total: 33 READMEs, 50 files, 3,555,850 bytes.

Known gaps, listed in DESIGN §18: a root-relative image path (`/images/x.png`) is not
resolved against a repository root (no corpus README relies on it); WebP and AVIF are
placeholders and no corpus README uses them (math and Mermaid are supported since M7/M8).
