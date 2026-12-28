#!/usr/bin/env node
/**
 * 零依赖 .island 插件包完整验签器（镜像宿主 crates/island-script/src/package/ 全部校验规则）
 *
 * 用法:
 *   node scripts/verify-island.mjs dist/sub2api-monitor-0.1.0.island
 */

import crypto from "node:crypto";
import fs from "node:fs";
import zlib from "node:zlib";

const MAX_PACKAGE = 64 * 1024 * 1024;
const MAX_MANIFEST = 256 * 1024;
const MIB = 1024 * 1024;

// RFC 8410 Ed25519 SPKI DER 前缀（12 字节）+ 32 字节原始公钥
const ED25519_SPKI_PREFIX = Buffer.from("302a300506032b6570032100", "hex");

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

function sha256Hex(buf) {
  return crypto.createHash("sha256").update(buf).digest("hex");
}

function b64uDecode(s) {
  if (!/^[A-Za-z0-9_-]*$/.test(s)) throw new Error("无效 base64url 字符");
  const pad = s.length % 4 === 0 ? "" : "=".repeat(4 - (s.length % 4));
  return Buffer.from(s.replaceAll("-", "+").replaceAll("_", "/") + pad, "base64");
}

function readZipStrict(buf, label) {
  if (buf.length > MAX_PACKAGE) throw new Error(`${label}: ZIP 超过 64 MiB`);
  // 定位 EOCD
  let eocdOff = -1;
  for (let i = buf.length - 22; i >= Math.max(0, buf.length - 65557); i--) {
    if (buf.readUInt32LE(i) === 0x06054b50) {
      eocdOff = i;
      break;
    }
  }
  if (eocdOff < 0) throw new Error(`${label}: 找不到 EOCD`);
  const totalEntries = buf.readUInt16LE(eocdOff + 10);
  const cdSize = buf.readUInt32LE(eocdOff + 12);
  const cdOff = buf.readUInt32LE(eocdOff + 16);
  if (cdOff + cdSize !== eocdOff) {
    throw new Error(`${label}: 中央目录边界不一致`);
  }

  const files = new Map();
  const upperSeen = new Set();
  let pos = cdOff;
  let expectedLocalOff = 0;

  for (let i = 0; i < totalEntries; i++) {
    if (buf.readUInt32LE(pos) !== 0x02014b50) throw new Error(`${label}: 无效中央目录头`);
    const cdFlags = buf.readUInt16LE(pos + 8);
    const cdMethod = buf.readUInt16LE(pos + 10);
    const cdCrc = buf.readUInt32LE(pos + 16);
    const cdCompSize = buf.readUInt32LE(pos + 20);
    const cdUncompSize = buf.readUInt32LE(pos + 24);
    const cdNameLen = buf.readUInt16LE(pos + 28);
    const cdExtraLen = buf.readUInt16LE(pos + 30);
    const cdCommentLen = buf.readUInt16LE(pos + 32);
    const cdExtAttr = buf.readUInt32LE(pos + 38);
    const localOff = buf.readUInt32LE(pos + 42);
    const name = buf.subarray(pos + 46, pos + 46 + cdNameLen).toString("utf8");
    pos += 46 + cdNameLen + cdExtraLen + cdCommentLen;

    // 检查别名冲突与 symlink/reparse
    const upper = name.toUpperCase();
    if (upperSeen.has(upper)) throw new Error(`${label}: 存在大小写重名条目 ${name}`);
    upperSeen.add(upper);
    const kind = (cdExtAttr >>> 16) & 0o170000;
    if (kind !== 0 && kind !== 0o100000 && kind !== 0o040000) {
      throw new Error(`${label}: 非法文件类型属性 ${name}`);
    }
    if (cdExtAttr & 0x0400) throw new Error(`${label}: 存在重解析点属性 ${name}`);
    if (cdMethod !== 0 && cdMethod !== 8) throw new Error(`${label}: 不支持的压缩方式 ${cdMethod}`);
    if (cdFlags & 0x0008) throw new Error(`${label}: 不应使用 Data Descriptor (${name})`);

    // 验证本地头严格一致且无重叠/间隙
    if (localOff !== expectedLocalOff) {
      throw new Error(`${label}: 本地头偏移不连续 (${name}: ${localOff} != ${expectedLocalOff})`);
    }
    if (buf.readUInt32LE(localOff) !== 0x04034b50) throw new Error(`${label}: 无效本地文件头`);
    const lFlags = buf.readUInt16LE(localOff + 6);
    const lMethod = buf.readUInt16LE(localOff + 8);
    const lCrc = buf.readUInt32LE(localOff + 14);
    const lCompSize = buf.readUInt32LE(localOff + 18);
    const lUncompSize = buf.readUInt32LE(localOff + 22);
    const lNameLen = buf.readUInt16LE(localOff + 26);
    const lExtraLen = buf.readUInt16LE(localOff + 28);
    const lName = buf.subarray(localOff + 30, localOff + 30 + lNameLen).toString("utf8");

    if (
      lName !== name ||
      lFlags !== cdFlags ||
      lMethod !== cdMethod ||
      lCrc !== cdCrc ||
      lCompSize !== cdCompSize ||
      lUncompSize !== cdUncompSize
    ) {
      throw new Error(`${label}: 本地头与中央目录不一致 (${name})`);
    }

    const dataStart = localOff + 30 + lNameLen + lExtraLen;
    const compData = buf.subarray(dataStart, dataStart + lCompSize);
    const data = cdMethod === 0 ? Buffer.from(compData) : zlib.inflateRawSync(compData);
    if (data.length !== cdUncompSize) throw new Error(`${label}: 解压长度不符 (${name})`);
    if (crc32(data) !== cdCrc) throw new Error(`${label}: CRC-32 校验失败 (${name})`);

    files.set(name, data);
    expectedLocalOff = dataStart + lCompSize;
  }

  if (expectedLocalOff !== cdOff) {
    throw new Error(`${label}: 数据区结尾与中央目录偏移不一致`);
  }
  return files;
}

function parseHeader(scriptText) {
  let rest = scriptText.replace(/^\ufeff/, "");
  if (rest.startsWith("#!")) {
    const nl = rest.indexOf("\n");
    rest = nl >= 0 ? rest.slice(nl + 1) : "";
  }
  rest = rest.trimStart();
  const m = rest.match(/^--\[(=*)\[/);
  if (!m) throw new Error("init.lua 缺少 Header 块注释");
  const closeIdx = rest.indexOf(`]${m[1]}]`, m[0].length);
  if (closeIdx < 0) throw new Error("init.lua Header 块注释未闭合");
  const lines = rest.slice(m[0].length, closeIdx).split(/\r?\n/);
  let i = 0;
  while (i < lines.length && lines[i].trim() === "") i++;
  if (lines[i]?.trim() !== "==IslandPlugin==") throw new Error("缺少 ==IslandPlugin==");
  i++;
  const fields = {};
  while (i < lines.length) {
    let line = lines[i++].trim();
    const cidx = line.search(/(?:^|\s)--/);
    if (cidx >= 0) line = line.slice(0, cidx).trimEnd();
    if (line === "==/IslandPlugin==") return fields;
    if (!line) continue;
    const sp = line.search(/\s/);
    fields[sp >= 0 ? line.slice(0, sp) : line] = sp >= 0 ? line.slice(sp + 1).trim() : "";
  }
  throw new Error("缺少 ==/IslandPlugin==");
}

function verify(filePath) {
  if (!filePath.toLowerCase().endsWith(".island")) throw new Error("文件扩展名须为 .island");
  const outerBuf = fs.readFileSync(filePath);
  const pkg = readZipStrict(outerBuf, "outer");

  // 条目白名单检查
  const nuspecs = [];
  for (const name of pkg.keys()) {
    if (name === "content/plugin.zip" || name === "store/icon.png" || name === "store/README.md"
      || name === "[Content_Types].xml" || name === "_rels/.rels") {
      continue;
    }
    if (name.endsWith(".nuspec") && !name.includes("/")) {
      nuspecs.push(name);
      continue;
    }
    if (name.startsWith("package/services/metadata/core-properties/") && name.endsWith(".psmdcp")) {
      continue;
    }
    throw new Error(`非法包条目: ${name}`);
  }
  if (nuspecs.length !== 1) throw new Error("必须包含且仅包含一个 .nuspec");

  const nuspecBuf = pkg.get(nuspecs[0]);
  if (nuspecBuf.length > MAX_MANIFEST) throw new Error(".nuspec 过大");
  const xml = nuspecBuf.toString("utf8");

  // 检查唯一 <?island-release ...?> 且位于 <package 之前
  const piMatches = [...xml.matchAll(/<\?island-release\s+([^?]+)\?>/g)];
  if (piMatches.length !== 1) throw new Error("必须包含且仅包含一条 island-release 签名指令");
  const pkgIdx = xml.indexOf("<package");
  if (pkgIdx < 0 || piMatches[0].index >= pkgIdx) {
    throw new Error("island-release 签名必须位于 <package> 根元素之前");
  }
  if (!xml.includes('<packageType name="IslandPlugin"')) {
    throw new Error("packageType 须为 IslandPlugin");
  }

  // JWS Ed25519 验签
  const token = piMatches[0][1].trim();
  const parts = token.split(".");
  if (parts.length !== 3) throw new Error("JWS 格式无效");
  const header = JSON.parse(b64uDecode(parts[0]).toString("utf8"));
  if (header.alg !== "EdDSA" || header.jwk?.kty !== "OKP" || header.jwk?.crv !== "Ed25519") {
    throw new Error("签名算法必须为 EdDSA / Ed25519");
  }
  const pubRaw = b64uDecode(header.jwk.x);
  const pubKey = crypto.createPublicKey({
    key: Buffer.concat([ED25519_SPKI_PREFIX, pubRaw]),
    format: "der",
    type: "spki",
  });
  const sigInput = Buffer.from(`${parts[0]}.${parts[1]}`, "utf8");
  const sig = b64uDecode(parts[2]);
  if (!crypto.verify(null, sigInput, pubKey, sig)) {
    throw new Error("Ed25519 签名校验失败");
  }

  const payload = JSON.parse(b64uDecode(parts[1]).toString("utf8"));
  if (payload.schema !== 1 || payload.role !== "plugin") {
    throw new Error("schema 或 role 不符");
  }
  if (nuspecs[0] !== `${payload.id}.nuspec`) {
    throw new Error(".nuspec 文件名与 id 不符");
  }
  if (!xml.includes(`<id>${payload.id}</id>`) || !xml.includes(`<version>${payload.version}</version>`)) {
    throw new Error(".nuspec id/version 与签名清单不符");
  }

  // 校验 store 资料
  for (const [key, entry] of [["readme", "store/README.md"], ["icon", "store/icon.png"]]) {
    const asset = payload.store?.[key];
    const data = pkg.get(entry);
    if (Boolean(asset) !== Boolean(data)) throw new Error(`store.${key} 与包内文件不一致`);
    if (asset && (asset.path !== entry || asset.size !== data.length || asset.size > MIB || asset.sha256 !== sha256Hex(data))) {
      throw new Error(`store.${key} 大小或 SHA-256 校验失败`);
    }
  }

  // 校验内层 content/plugin.zip
  const pluginZip = pkg.get("content/plugin.zip");
  if (!pluginZip || pluginZip.length !== payload.size || sha256Hex(pluginZip) !== payload.sha256) {
    throw new Error("content/plugin.zip 大小或 SHA-256 校验失败");
  }
  const inner = readZipStrict(pluginZip, "inner");
  const initBuf = inner.get("init.lua");
  if (!initBuf) throw new Error("plugin.zip 缺少 init.lua");

  // 核对 init.lua Header 与签名清单逐字段精确一致
  const hdr = parseHeader(initBuf.toString("utf8"));
  const checks = [
    ["id", hdr["@id"], payload.id],
    ["version", hdr["@version"], payload.version],
    ["name", hdr["@name"], payload.name],
    ["api", Number.parseInt(hdr["@api"], 10), payload.api],
    ["author", hdr["@author"], payload.author],
    ["description", hdr["@description"], payload.description],
    ["icon", hdr["@icon"], payload.icon],
    ["min_host", hdr["@min_host"], payload.min_host],
    ["license", hdr["@license"], payload.license],
    ["source", hdr["@source"], payload.source],
    ["tags", JSON.stringify(hdr["@tags"] ? hdr["@tags"].split(/\s+/) : []), JSON.stringify(payload.tags || [])],
  ];
  for (const [k, a, b] of checks) {
    if (a !== b) throw new Error(`Header 字段 ${k} 与签名清单不符: ${JSON.stringify(a)} != ${JSON.stringify(b)}`);
  }

  console.log(`VERIFIED: ${filePath}`);
  console.log(`ID: ${payload.id}  VERSION: ${payload.version}  API: ${payload.api}  MIN_HOST: ${payload.min_host || "-"}`);
  console.log(`INNER_FILES: ${Array.from(inner.keys()).join(", ")}`);
  console.log(`OUTER_FILES: ${Array.from(pkg.keys()).join(", ")}`);
  console.log(`PUBKEY: ${header.jwk.x}`);
  console.log(`SIZE: ${outerBuf.length} bytes  SHA256: ${sha256Hex(outerBuf)}`);
}

const target = process.argv[2];
if (!target) {
  console.error("用法: node scripts/verify-island.mjs <package.island>");
  process.exit(1);
}
verify(target);
