# 应用图标

白底上一笔画出的圆（圆相）：

- 毛笔从右上起笔，顺时针绕一圈，在顶上收笔，留一个口子。
- 笔画在底部最粗，像压在船底的龙骨和压舱物：重心在下面，怎么晃都会回正。这就是 Keel 的意思，也是“心平如镜”的那种平静。
- 不画信封，也不画船。

## 文件

| 外观 | 源文件 | 图标集里的 PNG |
| --- | --- | --- |
| 默认 | `keel-icon.svg`：白底，系统蓝 `#007AFF` | `AppIcon.png` |
| 深色 | `keel-icon-dark.svg`：`#1C1C1E` 底，`#4DA6FF` | `AppIcon-Dark.png` |
| 着色 | `keel-icon-tinted.svg`：黑底白笔，系统再上色 | `AppIcon-Tinted.png` |

笔画是沿圆周取点、按角度算出宽度后描成的轮廓，SVG 里就是一条闭合路径。

## 改了 SVG 之后

App Store 不收带透明通道的图标，所以 PNG 都是不透明的 RGB。改完 SVG 后这样重新生成 PNG：

```sh
cd "$(mktemp -d)" && npm i @resvg/resvg-js@2.6.2
NODE_PATH="$PWD/node_modules" node <仓库>/scripts/app-icon.js
```
