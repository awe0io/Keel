// Renders docs/icon/*.svg into the app icon set as opaque 1024×1024 RGB
// PNGs (the App Store rejects icons with an alpha channel).
//
//   cd "$(mktemp -d)" && npm i @resvg/resvg-js@2.6.2
//   NODE_PATH="$PWD/node_modules" node <repo>/scripts/app-icon.js
const fs = require('fs'), path = require('path'), zlib = require('zlib');
const { Resvg } = require('@resvg/resvg-js');

const root = path.join(__dirname, '..');
const out = path.join(root, 'App/Resources/Assets.xcassets/AppIcon.appiconset');
const icons = { 'keel-icon': 'AppIcon', 'keel-icon-dark': 'AppIcon-Dark', 'keel-icon-tinted': 'AppIcon-Tinted' };

const crcTable = Array.from({ length: 256 }, (_, n) => {
  let c = n;
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  return c >>> 0;
});
const crc = bytes => {
  let c = 0xffffffff;
  for (const b of bytes) c = crcTable[(c ^ b) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
};
const chunk = (type, data) => {
  const length = Buffer.alloc(4);
  length.writeUInt32BE(data.length);
  const body = Buffer.concat([Buffer.from(type), data]);
  const check = Buffer.alloc(4);
  check.writeUInt32BE(crc(body));
  return Buffer.concat([length, body, check]);
};

function rgbPNG({ width, height, pixels }) {
  const stride = width * 3 + 1;
  const raw = Buffer.alloc(stride * height);
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const s = (y * width + x) * 4, d = y * stride + 1 + x * 3;
      raw[d] = pixels[s]; raw[d + 1] = pixels[s + 1]; raw[d + 2] = pixels[s + 2];
    }
  }
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0);
  header.writeUInt32BE(height, 4);
  header[8] = 8; // bits per channel
  header[9] = 2; // RGB
  return Buffer.concat([
    Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]),
    chunk('IHDR', header), chunk('IDAT', zlib.deflateSync(raw, { level: 9 })), chunk('IEND', Buffer.alloc(0)),
  ]);
}

for (const [svg, png] of Object.entries(icons)) {
  const source = fs.readFileSync(path.join(root, 'docs/icon', `${svg}.svg`), 'utf8');
  const image = new Resvg(source, { fitTo: { mode: 'width', value: 1024 } }).render();
  fs.writeFileSync(path.join(out, `${png}.png`), rgbPNG(image));
  console.log(`${svg}.svg → ${png}.png`);
}
