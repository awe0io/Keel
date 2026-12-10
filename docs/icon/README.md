# 应用图标

一张信折成的纸船：船身就是信封，封口的 V 形折线和橙色封印都留在船身上，上面立着纸船的帆。

- 信：船身的折线和封印，一眼认出是信。
- Keel（龙骨）：船。信自己就是一条船，稳稳地把内容送到对方手里。

## 文件

| 外观 | 源文件 | 图标集里的 PNG |
| --- | --- | --- |
| 默认 | `keel-icon.svg` | `AppIcon.png` |
| 深色 | `keel-icon-dark.svg` | `AppIcon-Dark.png` |
| 着色 | `keel-icon-tinted.svg`（灰度，系统再上色） | `AppIcon-Tinted.png` |

## 颜色

颜色取苹果系统色的深浅，不用发闷的深海军蓝：

- 背景：渐变 `#2F9BFF` → `#0A6CF5`。
- 船：白色。暗面和折线用 `#D6E9FF`。
- 封印：系统橙 `#FF9500`。
- 深色外观：背景 `#2C2C2E` → `#121214`；船身 `#4DA6FF`，帆的暗面 `#2F7BFF`，折线 `#1E5FD9`；封印 `#FF9F0A`。

## 改了 SVG 之后

App Store 不收带透明通道的图标，所以 PNG 都是不透明的 RGB。改完 SVG 后这样重新生成 PNG：

```sh
cd "$(mktemp -d)" && npm i @resvg/resvg-js@2.6.2
NODE_PATH="$PWD/node_modules" node <仓库>/scripts/app-icon.js
```
