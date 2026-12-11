# 应用图标

一个纸质信封：浅色外观是白底黑信封，深色外观是黑底白信封（用户要求两者黑白互换）；纸面有细腻的渐变，下面一层柔和的投影，封口是一道系统蓝的细折线。做法参考了 Apple 邮件、Gmail 这类大厂图标：主体简单好认，靠做工出彩。

## 文件

| 外观 | 源文件 | 背景 | 折线 | 图标集里的 PNG |
| --- | --- | --- | --- | --- |
| 默认（浅色） | `keel-icon.svg` | 白 `#FFFFFF` → `#F1F2F5`，信封深灰 `#3A3A3C` → `#111113` | 蓝 `#5AB0FF` → `#1A73F0` | `AppIcon.png` |
| 深色 | `keel-icon-dark.svg` | 黑 `#141416` → `#050506` | 蓝 `#5AB0FF` → `#1A73F0` | `AppIcon-Dark.png` |
| 着色 | `keel-icon-tinted.svg` | 黑 | 灰（系统再上色） | `AppIcon-Tinted.png` |

## 改图标

1. 改 `make-svgs.py`，然后运行 `python3 make-svgs.py` 重新写出三个 SVG。
2. 把 SVG 渲染成图标集里的 PNG。App Store 不收带透明通道的图标，所以 PNG 都是不透明的 RGB：

   ```sh
   cd "$(mktemp -d)" && npm i @resvg/resvg-js@2.6.2
   NODE_PATH="$PWD/node_modules" node <仓库>/scripts/app-icon.js
   ```
