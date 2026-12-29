// One-line problem text safe for logs, status files and warnings.
export function sanitizeReason(err) {
  const text = err && typeof err === 'object' && 'message' in err ? err.message : String(err);
  return String(text).replace(/\s+/g, ' ').trim().slice(0, 300) || 'unknown error';
}
