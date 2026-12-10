# 应用图标

白底上随手勾出的一个信封：

- 一笔从左下起，绕过顶边和右边回到底边，左下角留一个没合上的口子，像随手画的；
- 再一笔是封口的 V。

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
