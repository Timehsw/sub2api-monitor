#!/usr/bin/env node
/**
 * 零依赖 NodeLane Island 插件打包与 Ed25519 签名脚本
 * 严格遵循 Wy2926/nodelane-island crates/island-script/src/package/ 源码规范
 *
 * 用法:
 *   node scripts/pack-island.mjs plugins/sub2api-monitor dist/sub2api-monitor-0.1.0.island
 */

import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import zlib from "node:zlib";

const MAX_PACKAGE = 64 * 1024 * 1024;
const MAX_MANIFEST = 256 * 1024;
const MAX_SCRIPT = 4 * 1024 * 1024;
const MIB = 1024 * 1024;

// RFC 8410 Ed25519 PKCS#8 DER 前缀（16 字节）+ 32 字节原始种子
const ED25519_PKCS8_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");

const CONTENT_TYPES = `<?xml version="1.0" encoding="utf-8"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
  <Default Extension="psmdcp" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>
  <Default Extension="nuspec" ContentType="application/octet-stream"/>
  <Default Extension="zip" ContentType="application/zip"/>
  <Default Extension="png" ContentType="image/png"/>
  <Default Extension="md" ContentType="text/markdown"/>
</Types>`;

// ==================== CRC-32 & 规范 ZIP 编码器 ====================
const CRC_TABLE = new Uint32Array(256);
for (let i = 0; i < 256; i++) {
  let c = i;
  for (let j = 0; j < 8; j++) {
    c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
  }
  CRC_TABLE[i] = c >>> 0;
}

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) >>> 0;
}

function isPureAscii(buf) {
  for (let i = 0; i < buf.length; i++) {
    if (buf[i] > 0x7f) return false;
  }
  return true;
}

/**
 * 构建完全确定性、无 Data Descriptor、本地头与中央目录完全一致的 ZIP
 * @param {Map<string, Buffer>} fileMap
 * @param {(name: string) => number} methodFor
 */
function encodeZip(fileMap, methodFor = () => 8) {
  const names = Array.from(fileMap.keys()).sort((a, b) =>
    Buffer.compare(Buffer.from(a, "utf8"), Buffer.from(b, "utf8"))
  );

  const localParts = [];
  const centralParts = [];
  let offset = 0;

  for (const name of names) {
    const nameBuf = Buffer.from(name, "utf8");
    const raw = fileMap.get(name);
    const isDir = name.endsWith("/");
    const method = isDir ? 0 : methodFor(name);
    const flags = isPureAscii(nameBuf) ? 0x0000 : 0x0800; // UTF-8 flag only when needed
    const crc = isDir ? 0 : crc32(raw);
    const compressed = isDir
      ? Buffer.alloc(0)
      : method === 0
        ? raw
        : zlib.deflateRawSync(raw, { level: 6 });

    // Local file header (30 bytes + name)
    const lfh = Buffer.alloc(30);
    lfh.writeUInt32LE(0x04034b50, 0); // signature
    lfh.writeUInt16LE(20, 4); // version needed (2.0)
    lfh.writeUInt16LE(flags, 6); // general purpose bit flag (bit 3 = 0, no data descriptor)
    lfh.writeUInt16LE(method, 8); // compression method (0 stored / 8 deflated)
    lfh.writeUInt16LE(0, 10); // mod time (DOS epoch 1980-01-01 00:00:00)
    lfh.writeUInt16LE(0x0021, 12); // mod date (1980-01-01)
    lfh.writeUInt32LE(crc, 14);
    lfh.writeUInt32LE(compressed.length, 18);
    lfh.writeUInt32LE(raw.length, 22);
    lfh.writeUInt16LE(nameBuf.length, 26);
    lfh.writeUInt16LE(0, 28); // extra len

    localParts.push(lfh, nameBuf, compressed);

    // Central directory header (46 bytes + name)
    const cdh = Buffer.alloc(46);
    cdh.writeUInt32LE(0x02014b50, 0); // signature
    cdh.writeUInt16LE(20, 4); // version made by (MS-DOS, 2.0)
    cdh.writeUInt16LE(20, 6); // version needed (2.0)
    cdh.writeUInt16LE(flags, 8);
    cdh.writeUInt16LE(method, 10);
    cdh.writeUInt16LE(0, 12); // mod time
    cdh.writeUInt16LE(0x0021, 14); // mod date (1980-01-01)
    cdh.writeUInt32LE(crc, 16);
    cdh.writeUInt32LE(compressed.length, 20);
    cdh.writeUInt32LE(raw.length, 24);
    cdh.writeUInt16LE(nameBuf.length, 28);
    cdh.writeUInt16LE(0, 30); // extra len
    cdh.writeUInt16LE(0, 32); // comment len
    cdh.writeUInt16LE(0, 34); // disk number start
    cdh.writeUInt16LE(0, 36); // internal attrs
    cdh.writeUInt32LE(0, 38); // external attrs (standard file, non-symlink, non-reparse)
    cdh.writeUInt32LE(offset, 42); // local header offset

    centralParts.push(cdh, nameBuf);
    offset += lfh.length + nameBuf.length + compressed.length;
  }

  const cdBuf = Buffer.concat(centralParts);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0); // signature
  eocd.writeUInt16LE(0, 4); // disk number
  eocd.writeUInt16LE(0, 6); // cd start disk
  eocd.writeUInt16LE(names.length, 8); // entries on disk
  eocd.writeUInt16LE(names.length, 10); // total entries
  eocd.writeUInt32LE(cdBuf.length, 12); // cd size
  eocd.writeUInt32LE(offset, 16); // cd offset
  eocd.writeUInt16LE(0, 20); // comment len

  const zipBuf = Buffer.concat([...localParts, cdBuf, eocd]);
  if (zipBuf.length > MAX_PACKAGE) {
    throw new Error("ZIP 超过 64 MiB 上限");
  }
  return zipBuf;
}

// ==================== 工具函数 ====================
function sha256Hex(buf) {
  return crypto.createHash("sha256").update(buf).digest("hex");
}

function base64url(buf) {
  return buf.toString("base64").replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
}

function escapeXml(s) {
  return String(s)
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&apos;");
}

function parseHeader(scriptText) {
  let rest = scriptText;
  if (rest.startsWith("\ufeff")) rest = rest.slice(1);
  if (rest.startsWith("#!")) {
    const nl = rest.indexOf("\n");
    rest = nl >= 0 ? rest.slice(nl + 1) : "";
  }
  rest = rest.trimStart();
  const openMatch = rest.match(/^--\[(=*)\[/);
  if (!openMatch) throw new Error("init.lua 缺少开头的块注释 Header");
  const equals = openMatch[1];
  const closeToken = `]${equals}]`;
  const bodyStart = openMatch[0].length;
  const closeIdx = rest.indexOf(closeToken, bodyStart);
  if (closeIdx < 0) throw new Error("init.lua Header 块注释未闭合");

  const lines = rest.slice(bodyStart, closeIdx).split(/\r?\n/);
  let i = 0;
  while (i < lines.length && lines[i].trim() === "") i++;
  if (i >= lines.length || lines[i].trim() !== "==IslandPlugin==") {
    throw new Error("缺少 ==IslandPlugin== Header 标记");
  }
  i++;

  const fields = {};
  let foundEnd = false;
  while (i < lines.length) {
    let line = lines[i].trim();
    i++;
    // 去掉行尾 -- 注释（须在开头或前面为空白）
    const cidx = line.search(/(?:^|\s)--/);
    if (cidx >= 0) {
      line = line.slice(0, cidx).trimEnd();
    }
    if (line === "==/IslandPlugin==") {
      foundEnd = true;
      break;
    }
    if (!line) continue;
    const sp = line.search(/\s/);
    const key = sp >= 0 ? line.slice(0, sp) : line;
    const val = sp >= 0 ? line.slice(sp + 1).trim() : "";
    if (!key.startsWith("@") || key.length === 1 || Object.hasOwn(fields, key)) {
      throw new Error(`无效或重复的 Header 字段: ${key}`);
    }
    fields[key] = val;
  }
  if (!foundEnd) throw new Error("缺少 ==/IslandPlugin==");
  for (const req of ["@id", "@name", "@version", "@api"]) {
    if (!fields[req]) throw new Error(`Header 缺少必填字段: ${req}`);
  }
  return fields;
}

function collectPluginFiles(rootDir) {
  const files = new Map();
  function walk(dir, relPrefix) {
    const entries = fs.readdirSync(dir, { withFileTypes: true });
    for (const entry of entries) {
      if (entry.name.startsWith(".")) continue;
      const fullPath = path.join(dir, entry.name);
      const relPath = relPrefix ? `${relPrefix}/${entry.name}` : entry.name;
      const stat = fs.lstatSync(fullPath);
      if (stat.isSymbolicLink()) {
        throw new Error(`不允许打包符号链接: ${relPath}`);
      }
      if (stat.isDirectory()) {
        walk(fullPath, relPath);
      } else if (stat.isFile()) {
        const data = fs.readFileSync(fullPath);
        if (relPath === "init.lua" && data.length > MAX_SCRIPT) {
          throw new Error("init.lua 超过 4 MiB 上限");
        }
        files.set(relPath, data);
      }
    }
  }
  walk(rootDir, "");
  if (!files.has("init.lua")) {
    throw new Error("目录插件必须包含 init.lua");
  }
  return files;
}

function loadOrCreateSeed(pluginId) {
  const localAppData = process.env.LOCALAPPDATA || path.join(os.homedir(), "AppData", "Local");
  const keyDir = path.join(localAppData, "Island", "dev-keys");
  const seedPath = path.join(keyDir, `${pluginId}.seed`);
  fs.mkdirSync(keyDir, { recursive: true });
  if (fs.existsSync(seedPath)) {
    const seed = fs.readFileSync(seedPath);
    if (seed.length !== 32) {
      throw new Error(`签名种子长度无效 (${seed.length} bytes): ${seedPath}`);
    }
    return { seed, seedPath, created: false };
  }
  const seed = crypto.randomBytes(32);
  fs.writeFileSync(seedPath, seed, { mode: 0o600 });
  return { seed, seedPath, created: true };
}

function signJws(payload, seed) {
  const privKey = crypto.createPrivateKey({
    key: Buffer.concat([ED25519_PKCS8_PREFIX, seed]),
    format: "der",
    type: "pkcs8",
  });
  const spki = crypto.createPublicKey(privKey).export({ format: "der", type: "spki" });
  const rawPub = spki.subarray(spki.length - 32);

  const header = {
    alg: "EdDSA",
    jwk: {
      kty: "OKP",
      crv: "Ed25519",
      x: base64url(rawPub),
    },
  };
  const input = `${base64url(Buffer.from(JSON.stringify(header), "utf8"))}.${base64url(Buffer.from(JSON.stringify(payload), "utf8"))}`;
  const sig = crypto.sign(null, Buffer.from(input, "utf8"), privKey);
  return {
    token: `${input}.${base64url(sig)}`,
    publicKey: header.jwk.x,
  };
}

function main() {
  const [inputArg, outputArg] = process.argv.slice(2);
  if (!inputArg || !outputArg) {
    console.error("用法: node scripts/pack-island.mjs <plugin_dir> <output.island>");
    process.exit(1);
  }
  const inputDir = path.resolve(inputArg);
  const outputPath = path.resolve(outputArg);
  if (!outputPath.toLowerCase().endsWith(".island")) {
    throw new Error("输出文件必须以 .island 结尾");
  }

  const pluginFiles = collectPluginFiles(inputDir);
  const header = parseHeader(pluginFiles.get("init.lua").toString("utf8"));
  const id = header["@id"];
  const version = header["@version"];

  if (!/^[a-z0-9]+(-[a-z0-9]+)*$/.test(id) || id === "host" || id.length > 64) {
    throw new Error(`插件 @id 无效: ${id}`);
  }
  if (!/^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/.test(version)) {
    throw new Error(`插件 @version 须为三段规范十进制整数: ${version}`);
  }

  const { seed, seedPath, created } = loadOrCreateSeed(id);
  for (const [name, buf] of pluginFiles.entries()) {
    if (buf.length === 32 && buf.equals(seed)) {
      throw new Error(`签名种子不能放在插件目录中: ${name}`);
    }
  }

  // 1. 内层 content/plugin.zip
  const pluginZip = encodeZip(pluginFiles, () => 8);
  const packageFiles = new Map();
  packageFiles.set("content/plugin.zip", pluginZip);

  // 2. 旁路商店资料 <pluginDir>.store/
  const storeDir = `${inputDir}.store`;
  const storeMeta = {};
  if (fs.existsSync(storeDir) && fs.statSync(storeDir).isDirectory()) {
    const readmePath = path.join(storeDir, "README.md");
    if (fs.existsSync(readmePath) && fs.statSync(readmePath).isFile()) {
      const readmeBuf = fs.readFileSync(readmePath);
      if (readmeBuf.length > MIB) throw new Error("README.md 超过 1 MiB");
      packageFiles.set("store/README.md", readmeBuf);
      storeMeta.readme = {
        path: "store/README.md",
        size: readmeBuf.length,
        sha256: sha256Hex(readmeBuf),
      };
    }
    const iconPath = path.join(storeDir, "icon.png");
    if (fs.existsSync(iconPath) && fs.statSync(iconPath).isFile()) {
      const iconBuf = fs.readFileSync(iconPath);
      if (iconBuf.length > MIB) throw new Error("icon.png 超过 1 MiB");
      packageFiles.set("store/icon.png", iconBuf);
      storeMeta.icon = {
        path: "store/icon.png",
        size: iconBuf.length,
        sha256: sha256Hex(iconBuf),
      };
    }
    const notesPath = path.join(storeDir, "release-notes.md");
    if (fs.existsSync(notesPath) && fs.statSync(notesPath).isFile()) {
      const notes = fs.readFileSync(notesPath, "utf8").replace(/^\ufeff/, "").trim();
      if (notes) storeMeta.release_notes = notes;
    }
  }

  // 3. 构造与 Rust Release::from_header 完全一致的 Payload
  const tags = header["@tags"] ? header["@tags"].split(/\s+/).filter(Boolean) : [];
  const release = {
    id,
    version,
    name: header["@name"],
    api: Number.parseInt(header["@api"], 10),
    size: pluginZip.length,
    sha256: sha256Hex(pluginZip),
  };
  if (header["@author"]) release.author = header["@author"];
  if (header["@description"]) release.description = header["@description"];
  if (header["@icon"]) release.icon = header["@icon"];
  if (header["@min_host"]) release.min_host = header["@min_host"];
  if (header["@license"]) release.license = header["@license"];
  if (header["@source"]) release.source = header["@source"];
  if (tags.length > 0) release.tags = tags;
  release.store = storeMeta;

  const payload = {
    schema: 1,
    role: "plugin",
    ...release,
  };
  const { token, publicKey } = signJws(payload, seed);

  // 4. 生成 .nuspec 与 OPC 外壳
  const authors = escapeXml(release.author || "未署名");
  const description = escapeXml(release.description || release.name);
  const title = escapeXml(release.name);
  const tagParts = ["island"];
  for (const t of tags) {
    if (t.toLowerCase() !== "island") tagParts.push(escapeXml(t));
  }
  const tagText = tagParts.join(" ");

  let optionalXml = "";
  if (release.license) optionalXml += `<license type="expression">${escapeXml(release.license)}</license>`;
  if (release.source) optionalXml += `<repository type="git" url="${escapeXml(release.source)}" />`;
  if (storeMeta.icon) optionalXml += `<icon>${storeMeta.icon.path}</icon>`;
  if (storeMeta.readme) optionalXml += `<readme>${storeMeta.readme.path}</readme>`;
  if (storeMeta.release_notes) optionalXml += `<releaseNotes>${escapeXml(storeMeta.release_notes)}</releaseNotes>`;

  const nuspec = `<?xml version="1.0" encoding="utf-8"?>
<?island-release ${token}?>
<package xmlns="http://schemas.microsoft.com/packaging/2013/05/nuspec.xsd">
  <metadata>
    <id>${id}</id>
    <version>${version}</version>
    <title>${title}</title>
    <authors>${authors}</authors>
    <description>${description}</description>
    <tags>${tagText}</tags>
    <packageTypes><packageType name="IslandPlugin" /></packageTypes>
    ${optionalXml}
  </metadata>
</package>`;
  const nuspecBuf = Buffer.from(nuspec, "utf8");
  if (nuspecBuf.length > MAX_MANIFEST) throw new Error(".nuspec 超过 256 KiB");

  const propsPath = `package/services/metadata/core-properties/${id}.psmdcp`;
  const rels = `<?xml version="1.0" encoding="utf-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Type="http://schemas.microsoft.com/packaging/2010/07/manifest" Target="/${id}.nuspec" Id="R1"/>
  <Relationship Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="/${propsPath}" Id="R2"/>
</Relationships>`;
  const core = `<?xml version="1.0" encoding="utf-8"?>
<coreProperties xmlns="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <dc:creator>${authors}</dc:creator>
  <dc:description>${description}</dc:description>
  <dc:identifier>${id}</dc:identifier>
  <version>${version}</version>
  <dc:title>${title}</dc:title>
  <keywords>${tagText}</keywords>
</coreProperties>`;

  packageFiles.set(`${id}.nuspec`, nuspecBuf);
  packageFiles.set("[Content_Types].xml", Buffer.from(CONTENT_TYPES, "utf8"));
  packageFiles.set("_rels/.rels", Buffer.from(rels, "utf8"));
  packageFiles.set(propsPath, Buffer.from(core, "utf8"));

  // 5. 外层 .island 包（content/plugin.zip 使用 Stored，其余 Deflated）
  const outZip = encodeZip(packageFiles, (name) => (name === "content/plugin.zip" ? 0 : 8));
  fs.mkdirSync(path.dirname(outputPath), { recursive: true });
  fs.writeFileSync(outputPath, outZip);

  console.log(`PACKED: ${outputPath} (${outZip.length} bytes)`);
  console.log(`ID: ${id}  VERSION: ${version}  API: ${release.api}  MIN_HOST: ${release.min_host || "-"}`);
  console.log(`PUBKEY: ${publicKey}`);
  console.log(`SEED: ${seedPath} (${created ? "new" : "reused"})`);
}

main();
