// Confirm tokens. A token carries the subscriber's address and when it was issued, so
// it is sealed with AES-256-GCM rather than only signed: the address never appears
// readable in a link, and a forged, edited or truncated token fails to open.
import { createCipheriv, createDecipheriv, createHash, randomBytes } from 'node:crypto';

const keyFrom = (secret) => {
  if (!secret) throw new Error('TOKEN_SECRET is not set');
  return createHash('sha256').update(secret).digest(); // 32 bytes for AES-256
};

export const seal = (claim, secret = process.env.TOKEN_SECRET) => {
  const iv = randomBytes(12);
  const cipher = createCipheriv('aes-256-gcm', keyFrom(secret), iv);
  const body = Buffer.concat([cipher.update(JSON.stringify(claim)), cipher.final()]);
  return Buffer.concat([iv, body, cipher.getAuthTag()]).toString('base64url');
};

// Returns the claim, or null for anything that is not a token this secret sealed.
export const open = (token, secret = process.env.TOKEN_SECRET) => {
  try {
    const raw = Buffer.from(String(token ?? ''), 'base64url');
    if (raw.length < 12 + 16 + 1) return null;
    const decipher = createDecipheriv('aes-256-gcm', keyFrom(secret), raw.subarray(0, 12));
    decipher.setAuthTag(raw.subarray(-16));
    const text = Buffer.concat([decipher.update(raw.subarray(12, -16)), decipher.final()]).toString();
    return JSON.parse(text);
  } catch {
    return null;
  }
};
