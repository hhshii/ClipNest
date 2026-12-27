import { bytesEqual, concatBytes, toArrayBuffer, utf8Encode } from './Encoding';

export const CNL2_MAGIC = new Uint8Array([0x43, 0x4e, 0x4c, 0x32]);
export const CNL2_VERSION = 0x02;
export const CNL2_PUBLIC_KEY_BYTES = 65;
export const CNL2_NONCE_BYTES = 32;
export const CNL2_MAC_BYTES = 32;
export const CNL2_HELLO_BYTES = 4 + 1 + CNL2_PUBLIC_KEY_BYTES + CNL2_NONCE_BYTES + CNL2_MAC_BYTES;
export const CNL2_GCM_TAG_BYTES = 16;

const HEADER = new Uint8Array([0x43, 0x4e, 0x4c, 0x32, CNL2_VERSION]);
const C2S_AUTH = utf8Encode('clipnest.lan.v2.c2s');
const S2C_AUTH = utf8Encode('clipnest.lan.v2.s2c');
const C2S_KEY = utf8Encode('clipnest.lan.v2.key.c2s');
const S2C_KEY = utf8Encode('clipnest.lan.v2.key.s2c');
const C2S_IV = utf8Encode('clipnest.lan.v2.iv.c2s');
const S2C_IV = utf8Encode('clipnest.lan.v2.iv.s2c');
const subtle = (): SubtleCrypto => globalThis.crypto.subtle;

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

async function hmacSha256(key: Uint8Array, data: Uint8Array): Promise<Uint8Array> {
  const k = await subtle().importKey('raw', toArrayBuffer(key), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return new Uint8Array(await subtle().sign('HMAC', k, toArrayBuffer(data)));
}

function parseHello(wire: Uint8Array): { pub: Uint8Array; nonce: Uint8Array; mac: Uint8Array } {
  if (wire.length !== CNL2_HELLO_BYTES || !bytesEqual(wire.subarray(0, 5), HEADER) || wire[5] !== 0x04) {
    throw new Error('Invalid CNL2 hello');
  }
  return { pub: wire.slice(5, 70), nonce: wire.slice(70, 102), mac: wire.slice(102, 134) };
}

async function genP256(): Promise<{ privateKey: CryptoKey; pub: Uint8Array; nonce: Uint8Array }> {
  const pair = await subtle().generateKey({ name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveBits']);
  return {
    privateKey: pair.privateKey,
    pub: new Uint8Array(await subtle().exportKey('raw', pair.publicKey)),
    nonce: globalThis.crypto.getRandomValues(new Uint8Array(CNL2_NONCE_BYTES)),
  };
}

async function deriveSession(priv: CryptoKey, peerPub: Uint8Array, psk: Uint8Array, transcript: Uint8Array, isClient: boolean): Promise<CNL2Session> {
  const peerKey = await subtle().importKey('raw', toArrayBuffer(peerPub), { name: 'ECDH', namedCurve: 'P-256' }, false, []);
  const shared = new Uint8Array(await subtle().deriveBits({ name: 'ECDH', public: peerKey }, priv, 256));
  const [salt, baseKey] = await Promise.all([
    subtle().digest('SHA-256', toArrayBuffer(transcript)),
    subtle().importKey('raw', toArrayBuffer(concatBytes([shared, psk])), 'HKDF', false, ['deriveBits']),
  ]);
  const derive = (info: Uint8Array, bytes: number): Promise<ArrayBuffer> =>
    subtle().deriveBits({ name: 'HKDF', hash: 'SHA-256', salt, info: toArrayBuffer(info) }, baseKey, bytes * 8);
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
  return { privateKey, publicKeyX963: pub, clientNonce: nonce, wireMessage: concatBytes([HEADER, pub, nonce, mac]) };
}

export async function processCNL2ClientHello(clientHelloWire: Uint8Array, psk: Uint8Array): Promise<CNL2ServerHandshakeResult> {
  const { pub: cPub, nonce: cNonce, mac: cAuth } = parseHello(clientHelloWire);
  if (!bytesEqual(cAuth, await hmacSha256(psk, concatBytes([C2S_AUTH, cPub, cNonce])))) {
    throw new Error('CNL2 client PSK authentication failed');
  }
  const { privateKey, pub: sPub, nonce: sNonce } = await genP256();
  const transcript = concatBytes([HEADER, cPub, cNonce, sPub, sNonce]);
  const [sAuth, session] = await Promise.all([
    hmacSha256(psk, concatBytes([S2C_AUTH, transcript])),
    deriveSession(privateKey, cPub, psk, transcript, false),
  ]);
  return { serverHelloWire: concatBytes([HEADER, sPub, sNonce, sAuth]), session };
}

export async function finishCNL2ClientHandshake(state: CNL2ClientHelloState, serverHelloWire: Uint8Array, psk: Uint8Array): Promise<CNL2Session> {
  const { pub: sPub, nonce: sNonce, mac: sAuth } = parseHello(serverHelloWire);
  const transcript = concatBytes([HEADER, state.publicKeyX963, state.clientNonce, sPub, sNonce]);
  if (!bytesEqual(sAuth, await hmacSha256(psk, concatBytes([S2C_AUTH, transcript])))) {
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
    const enc = new Uint8Array(await subtle().encrypt(
      this.params(this.sendNonceBase, this.sendSeq++, plaintext.length), this.sendKey, toArrayBuffer(plaintext)
    ));
    const out = new Uint8Array(4 + enc.length);
    new DataView(out.buffer).setUint32(0, enc.length, false);
    out.set(enc, 4);
    return out;
  }

  async openRecordBody(body: Uint8Array): Promise<Uint8Array> {
    if (body.length <= CNL2_GCM_TAG_BYTES) throw new Error('Invalid CNL2 frame length');
    return new Uint8Array(await subtle().decrypt(
      this.params(this.recvNonceBase, this.recvSeq++, body.length - CNL2_GCM_TAG_BYTES), this.recvKey, toArrayBuffer(body)
    ));
  }

  private params(base: Uint8Array, seq: bigint, len: number): AesGcmParams {
    const iv = new Uint8Array(12);
    iv.set(base.subarray(0, 4), 0);
    new DataView(iv.buffer).setBigUint64(4, seq, false);
    const aad = new Uint8Array(12);
    const dv = new DataView(aad.buffer);
    dv.setBigUint64(0, seq, false);
    dv.setUint32(8, len >>> 0, false);
    return { name: 'AES-GCM', iv: iv.buffer, additionalData: aad.buffer, tagLength: 128 };
  }
}
