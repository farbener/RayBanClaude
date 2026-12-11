/**
 * Video uploads from the app (glasses recordings), resumable in chunks.
 *
 * The app sends each recorded segment in chunks of at most VIDEO_CHUNK_MAX_MB to
 * `POST /api/video/chunk` (headers X-Upload-Id, X-Offset), then `POST /api/video/finish`
 * with the SHA-256 of the whole file. Only when the hash matches does the file move from
 * `<dir>/.partial/` to `<dir>/YYYY-MM-DD/HHMMSS-<id>.mp4`, and only then does the app
 * delete its copy. A wrong offset returns the size the server already has, so an
 * interrupted upload continues where it stopped.
 *
 * Off unless RAYBANCLAUDE_VIDEO_DIR points to a folder (e.g. a NAS share).
 */

import { appendFileSync, existsSync, mkdirSync, openSync, readSync, closeSync, readdirSync, renameSync, statSync, unlinkSync } from 'fs'
import { dirname, join } from 'path'
import { MP4_BRAND_END, MP4_BRAND_START, MP4_FTYP, MS_PER_DAY, VIDEO_CHUNK_MAX_BYTES, VIDEO_MAX_BYTES, VIDEO_PARTIAL_TTL_DAYS } from './constants.ts'
import { HTTP_BAD_REQUEST, HTTP_CONFLICT, HTTP_NOT_FOUND, HTTP_PAYLOAD_TOO_LARGE, HTTP_UNPROCESSABLE } from './constants.ts'
import { RECORDED_AT, SHA256_HEX, UPLOAD_ID } from './patterns.ts'

export const VIDEO_DIR_ENV = 'RAYBANCLAUDE_VIDEO_DIR'
const PARTIAL_DIR = '.partial'
const PARTIAL_EXT = '.part'
const VIDEO_EXT = '.mp4'
/** Characters of the upload id kept in the final file name */
const NAME_ID_CHARS = 8
/** "20261211-131500" → date "2026-12-11", time "131500" */
const DATE_PARTS: readonly (readonly [number, number])[] = [[0, 4], [4, 6], [6, 8]]
const TIME_START = 9

/** Error with an HTTP status and, for offset conflicts, the size the server already has. */
export class VideoError extends Error {
  constructor(readonly status: number, message: string, readonly size?: number) {
    super(message)
    this.name = 'VideoError'
  }
}

export interface FinishedVideo {
  readonly name: string
  readonly sha256: string
  readonly bytes: number
}

function partialPath(dir: string, uploadId: string): string {
  return join(dir, PARTIAL_DIR, `${uploadId}${PARTIAL_EXT}`)
}

/** Relative path of the finished file, e.g. "2026-12-11/131500-1a2b3c4d.mp4" */
export function finalName(uploadId: string, recordedAt: string): string {
  const day = DATE_PARTS.map(([from, to]) => recordedAt.slice(from, to)).join('-')
  return join(day, `${recordedAt.slice(TIME_START)}-${uploadId.slice(0, NAME_ID_CHARS)}${VIDEO_EXT}`)
}

function requireUploadId(raw: unknown): string {
  if (typeof raw !== 'string' || !UPLOAD_ID.test(raw)) throw new VideoError(HTTP_BAD_REQUEST, 'Invalid upload id')
  return raw
}

function sizeOf(path: string): number {
  return existsSync(path) ? statSync(path).size : 0
}

/** Appends one chunk. Returns the new size; a wrong offset throws 409 with the current size. */
export function appendChunk(dir: string, rawId: unknown, rawOffset: unknown, bytes: Uint8Array): number {
  const uploadId = requireUploadId(rawId)
  const offset = Number(rawOffset)
  if (!Number.isSafeInteger(offset) || offset < 0) throw new VideoError(HTTP_BAD_REQUEST, 'Invalid offset')
  if (!bytes.length) throw new VideoError(HTTP_BAD_REQUEST, 'Empty chunk')
  if (bytes.length > VIDEO_CHUNK_MAX_BYTES) throw new VideoError(HTTP_PAYLOAD_TOO_LARGE, 'Chunk is too large')
  mkdirSync(join(dir, PARTIAL_DIR), { recursive: true })
  const path = partialPath(dir, uploadId)
  const current = sizeOf(path)
  if (offset !== current) throw new VideoError(HTTP_CONFLICT, 'Offset does not match', current)
  if (current + bytes.length > VIDEO_MAX_BYTES) throw new VideoError(HTTP_PAYLOAD_TOO_LARGE, 'Video is too large')
  appendFileSync(path, bytes)
  return current + bytes.length
}

export async function sha256File(path: string): Promise<string> {
  const hasher = new Bun.CryptoHasher('sha256')
  await Bun.file(path).stream().pipeTo(new WritableStream({ write: chunk => { hasher.update(chunk) } }))
  return hasher.digest('hex')
}

/** MP4/MOV files carry "ftyp" in bytes 4–7. */
function looksLikeMp4(path: string): boolean {
  const header = Buffer.alloc(MP4_BRAND_END)
  const fd = openSync(path, 'r')
  const read = readSync(fd, header, 0, MP4_BRAND_END, 0)
  closeSync(fd)
  return read === MP4_BRAND_END && header.subarray(MP4_BRAND_START, MP4_BRAND_END).toString('latin1') === MP4_FTYP
}

/**
 * Checks the hash and moves the file into place. Idempotent: if the app retries after a lost
 * response, the already finished file with the same hash counts as success.
 */
export async function finishUpload(dir: string, rawId: unknown, rawSha: unknown, rawRecordedAt: unknown): Promise<FinishedVideo> {
  const uploadId = requireUploadId(rawId)
  if (typeof rawSha !== 'string' || !SHA256_HEX.test(rawSha)) throw new VideoError(HTTP_BAD_REQUEST, 'Invalid sha256')
  if (typeof rawRecordedAt !== 'string' || !RECORDED_AT.test(rawRecordedAt)) throw new VideoError(HTTP_BAD_REQUEST, 'Invalid recorded_at')
  const name = finalName(uploadId, rawRecordedAt)
  const target = join(dir, name)
  const partial = partialPath(dir, uploadId)

  if (!existsSync(partial)) {
    if (existsSync(target) && (await sha256File(target)) === rawSha) return { name, sha256: rawSha, bytes: sizeOf(target) }
    throw new VideoError(HTTP_NOT_FOUND, 'Unknown upload')
  }
  const actual = await sha256File(partial)
  if (actual !== rawSha || !looksLikeMp4(partial)) {
    unlinkSync(partial) // start over – the app sends the file again from offset 0
    throw new VideoError(HTTP_UNPROCESSABLE, 'Checksum or file type does not match – upload again', 0)
  }
  mkdirSync(dirname(target), { recursive: true })
  renameSync(partial, target)
  return { name, sha256: actual, bytes: sizeOf(target) }
}

/** Removes partial uploads that have not been continued for VIDEO_PARTIAL_TTL_DAYS. */
export function cleanupPartials(dir: string, now: number = Date.now()): number {
  const partials = join(dir, PARTIAL_DIR)
  if (!existsSync(partials)) return 0
  const cutoff = now - VIDEO_PARTIAL_TTL_DAYS * MS_PER_DAY
  const stale = readdirSync(partials)
    .filter(name => name.endsWith(PARTIAL_EXT))
    .map(name => join(partials, name))
    .filter(path => statSync(path).mtimeMs < cutoff)
  stale.forEach(path => unlinkSync(path))
  return stale.length
}
