# 应用图标

白底上几笔线条勾出一条帆船：

- 船身是一个信封：梯形外框加封口的 V 形折线。
- 上面一根桅杆和一面鼓起的帆。

看起来既是一封信，也是一条船，对应 Keel（龙骨）这个名字。

## 文件

| 外观 | 源文件 | 图标集里的 PNG |
| --- | --- | --- |
| 默认 | `keel-icon.svg`：白底，系统蓝 `#007AFF` 线条 | `AppIcon.png` |
| 深色 | `keel-icon-dark.svg`：`#1C1C1E` 底，`#4DA6FF` 线条 | `AppIcon-Dark.png` |
| 着色 | `keel-icon-tinted.svg`：黑底白线，系统再上色 | `AppIcon-Tinted.png` |

线宽是画布 1024 的 64，缩到 60 px 时还看得清。

## 改了 SVG 之后

App Store 不收带透明通道的图标，所以 PNG 都是不透明的 RGB。改完 SVG 后这样重新生成 PNG：

```sh
cd "$(mktemp -d)" && npm i @resvg/resvg-js@2.6.2
NODE_PATH="$PWD/node_modules" node <仓库>/scripts/app-icon.js
```
