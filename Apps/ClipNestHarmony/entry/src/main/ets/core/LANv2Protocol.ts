import { concatBytes, utf8Encode } from './Encoding';

export const CNL2_MAGIC = new Uint8Array([0x43, 0x4e, 0x4c, 0x32]);
export const CNL2_VERSION = 0x02;
export const CNL2_PUBLIC_KEY_BYTES = 65;
export const CNL2_NONCE_BYTES = 32;
export const CNL2_MAC_BYTES = 32;
export const CNL2_HELLO_BYTES = 4 + 1 + CNL2_PUBLIC_KEY_BYTES + CNL2_NONCE_BYTES + CNL2_MAC_BYTES;
export const CNL2_GCM_TAG_BYTES = 16;

const VER = new Uint8Array([CNL2_VERSION]);
const C2S_AUTH = utf8Encode('clipnest.lan.v2.c2s');
const S2C_AUTH = utf8Encode('clipnest.lan.v2.s2c');
const C2S_KEY = utf8Encode('clipnest.lan.v2.key.c2s');
const S2C_KEY = utf8Encode('clipnest.lan.v2.key.s2c');
const C2S_IV = utf8Encode('clipnest.lan.v2.iv.c2s');
const S2C_IV = utf8Encode('clipnest.lan.v2.iv.s2c');
const subtle = () => globalThis.crypto.subtle;

export interface CNL2ClientHelloState {
  privateKey: CryptoKey;
  publicKeyX963: Uint8Array;
  clientNonce: Uint8Array;
  wireMessage: Uint8Array;
}

export interface CNL2ServerHandshakeResult {
  serverHelloWire: Uint8Array;
  session: CNL2Session;
}

const toBuf = (b: Uint8Array): ArrayBuffer => b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength) as ArrayBuffer;

async function hmacSha256(key: Uint8Array, data: Uint8Array): Promise<Uint8Array> {
  const k = await subtle().importKey('raw', toBuf(key), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return new Uint8Array(await subtle().sign('HMAC', k, toBuf(data)));
}

function ctEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}

function parseHello(wire: Uint8Array) {
  if (wire.length !== CNL2_HELLO_BYTES || wire[0] !== CNL2_MAGIC[0] || wire[1] !== CNL2_MAGIC[1] ||
      wire[2] !== CNL2_MAGIC[2] || wire[3] !== CNL2_MAGIC[3] || wire[4] !== CNL2_VERSION || wire[5] !== 0x04) {
    throw new Error('Invalid CNL2 hello');
  }
  return { pub: wire.slice(5, 70), nonce: wire.slice(70, 102), mac: wire.slice(102, 134) };
}

async function genP256() {
  const pair = await subtle().generateKey({ name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveBits']);
  const pub = new Uint8Array(await subtle().exportKey('raw', pair.publicKey));
  const nonce = new Uint8Array(CNL2_NONCE_BYTES);
  globalThis.crypto.getRandomValues(nonce);
  return { privateKey: pair.privateKey, pub, nonce };
}

async function deriveSession(priv: CryptoKey, peerRawPub: Uint8Array, psk: Uint8Array, transcript: Uint8Array, isClient: boolean) {
  const peerKey = await subtle().importKey('raw', toBuf(peerRawPub), { name: 'ECDH', namedCurve: 'P-256' }, false, []);
  const shared = new Uint8Array(await subtle().deriveBits({ name: 'ECDH', public: peerKey }, priv, 256));
  const [saltBuf, baseKey] = await Promise.all([
    subtle().digest('SHA-256', toBuf(transcript)),
    subtle().importKey('raw', toBuf(concatBytes([shared, psk])), 'HKDF', false, ['deriveBits']),
  ]);
  const derive = (info: Uint8Array, bytes: number) =>
    subtle().deriveBits({ name: 'HKDF', hash: 'SHA-256', salt: saltBuf, info: toBuf(info) }, baseKey, bytes * 8);
  const [c2sK, s2cK, c2sIV, s2cIV] = await Promise.all([
    derive(C2S_KEY, 32), derive(S2C_KEY, 32), derive(C2S_IV, 4), derive(S2C_IV, 4),
  ]);
  const [sendKey, recvKey] = await Promise.all([
    subtle().importKey('raw', isClient ? c2sK : s2cK, 'AES-GCM', false, ['encrypt']),
    subtle().importKey('raw', isClient ? s2cK : c2sK, 'AES-GCM', false, ['decrypt']),
  ]);
  return new CNL2Session(sendKey, new Uint8Array(isClient ? c2sIV : s2cIV), recvKey, new Uint8Array(isClient ? s2cIV : c2sIV));
}

export async function makeCNL2ClientHello(psk: Uint8Array): Promise<CNL2ClientHelloState> {
  const { privateKey, pub, nonce } = await genP256();
  const mac = await hmacSha256(psk, concatBytes([C2S_AUTH, pub, nonce]));
  return { privateKey, publicKeyX963: pub, clientNonce: nonce, wireMessage: concatBytes([CNL2_MAGIC, VER, pub, nonce, mac]) };
}

export async function processCNL2ClientHello(clientHelloWire: Uint8Array, psk: Uint8Array): Promise<CNL2ServerHandshakeResult> {
  const { pub: cPub, nonce: cNonce, mac: cAuth } = parseHello(clientHelloWire);
  if (!ctEqual(cAuth, await hmacSha256(psk, concatBytes([C2S_AUTH, cPub, cNonce])))) {
    throw new Error('CNL2 client PSK authentication failed');
  }
  const { privateKey, pub: sPub, nonce: sNonce } = await genP256();
  const transcript = concatBytes([CNL2_MAGIC, VER, cPub, cNonce, sPub, sNonce]);
  const [sAuth, session] = await Promise.all([
    hmacSha256(psk, concatBytes([S2C_AUTH, transcript])),
    deriveSession(privateKey, cPub, psk, transcript, false),
  ]);
  return { serverHelloWire: concatBytes([CNL2_MAGIC, VER, sPub, sNonce, sAuth]), session };
}

export async function finishCNL2ClientHandshake(state: CNL2ClientHelloState, serverHelloWire: Uint8Array, psk: Uint8Array): Promise<CNL2Session> {
  const { pub: sPub, nonce: sNonce, mac: sAuth } = parseHello(serverHelloWire);
  const transcript = concatBytes([CNL2_MAGIC, VER, state.publicKeyX963, state.clientNonce, sPub, sNonce]);
  if (!ctEqual(sAuth, await hmacSha256(psk, concatBytes([S2C_AUTH, transcript])))) {
    throw new Error('CNL2 server PSK authentication failed');
  }
  return deriveSession(state.privateKey, sPub, psk, transcript, true);
}

export class CNL2Session {
  private sendSeq = 0n;
  private recvSeq = 0n;

  constructor(
    private readonly sendKey: CryptoKey,
    private readonly sendNonceBase: Uint8Array,
    private readonly recvKey: CryptoKey,
    private readonly recvNonceBase: Uint8Array
  ) {}

  async sealFramedRecord(plaintext: Uint8Array): Promise<Uint8Array> {
    if (plaintext.length === 0) throw new Error('Empty CNL2 plaintext');
    const seq = this.sendSeq++;
    const enc = new Uint8Array(await subtle().encrypt(
      { name: 'AES-GCM', iv: this.nonce(this.sendNonceBase, seq), additionalData: this.aad(seq, plaintext.length), tagLength: 128 },
      this.sendKey, toBuf(plaintext)
    ));
    const out = new Uint8Array(4 + enc.length);
    new DataView(out.buffer).setUint32(0, enc.length, false);
    out.set(enc, 4);
    return out;
  }

  async openRecordBody(body: Uint8Array): Promise<Uint8Array> {
    if (body.length <= CNL2_GCM_TAG_BYTES) throw new Error('Invalid CNL2 frame length');
    const seq = this.recvSeq++;
    return new Uint8Array(await subtle().decrypt(
      { name: 'AES-GCM', iv: this.nonce(this.recvNonceBase, seq), additionalData: this.aad(seq, body.length - CNL2_GCM_TAG_BYTES), tagLength: 128 },
      this.recvKey, toBuf(body)
    ));
  }

  private nonce(base: Uint8Array, seq: bigint): ArrayBuffer {
    const out = new Uint8Array(12);
    out.set(base.subarray(0, 4), 0);
    new DataView(out.buffer).setBigUint64(4, seq, false);
    return out.buffer;
  }

  private aad(seq: bigint, len: number): ArrayBuffer {
    const out = new Uint8Array(12);
    const dv = new DataView(out.buffer);
    dv.setBigUint64(0, seq, false);
    dv.setUint32(8, len >>> 0, false);
    return out.buffer;
  }
}
