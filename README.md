# bidama-kakehashi

kakehashi (架け橋): a bridge — blue speaks Nix, Nix runs blue, and a rebuild does only the work that changed. Its levels: `tehai` (手配, arranging workers), `souji` (掃除, cleaning), `nikkusu` (ニックス, Nix, as data), `kijun` (基準, standard), `hyouka` (評価, evaluation), `kirikae` (切り替え, switching over)

kakehashi (架け橋): a blue bidama: a bridge — blue speaks Nix, Nix runs blue, and a rebuild does only the work that changed. Its levels

## Use

In a project's Bluefile:

```
source("bidama-kakehashi", "github:pleme-io/bidama-kakehashi", "bidamas")
```

Then run `blue lock .` and load it from a `.b` file:

```
use("kakehashi", ...)
```

## Develop

```
nix flake check
BLUE_PATH=bidamas blue test bidamas/kakehashi/kakehashi.b
```

`nix flake update blue` takes a new blue.

## History

Split from pleme-io/blue's `bidamas/kakehashi` with its history.
