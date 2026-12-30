import request from '@ohos.request'
import { http } from '@kit.NetworkKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { common } from '@kit.AbilityKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import mux from 'libdownplaymux.so'
import { Clip, mp4, isMediaHead, isCompleteStream, parseContentRangeStart, parseContentRangeTotal, needsRangeHost, shouldRetryWithRange, hostOf } from './Model'
import { comments, headers } from './Sources'

const tag = 'DPLogin'
const domain = 0x0001

interface TrackPool {
  v: string[]
  a: string[]
  vi: number
  ai: number
  agentRetries: number
  direct: boolean
  recovering: boolean
}
interface StreamResult {
  bytes: number
  total: number
}
const pools: Map<string, TrackPool> = new Map<string, TrackPool>()

export class Job {
  id: string = ''
  title: string = ''
  site: string = ''
  quality: string = ''
  size: number = 0
  cid: number = 0
  path: string = ''
  cover: string = ''
  share?: string
  photoId?: string
  state: string = '等待中'
  bytes: number = 0
  split: boolean = false  // separate video and audio tracks that must be merged
  aid: string = ''         // download task of the audio track
  vpath: string = ''
  apath: string = ''
}

function write(path: string, content: string): void {
  const f = fs.openSync(path + '.tmp', fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY)
  try {
    fs.writeSync(f.fd, content)
  } finally {
    fs.closeSync(f)
  }
  fs.renameSync(path + '.tmp', path)
}

export function save(dir: string, jobs: Job[]): void {
  write(dir + '/queue.json', JSON.stringify(jobs))
}

export function restore(dir: string): Job[] {
  const path = dir + '/queue.json'
  if (!fs.accessSync(path)) return []
  const jobs = JSON.parse(fs.readTextSync(path)) as Job[]
  jobs.forEach((job: Job) => {
    if (job.state === '已完成') verify(job)
  })
  return jobs
}

function verify(job: Job): void {
  job.state = '文件异常'
  if (!fs.accessSync(job.path)) return
  const f = fs.openSync(job.path, fs.OpenMode.READ_ONLY)
  try {
    job.bytes = fs.statSync(f.fd).size
    const buffer = new ArrayBuffer(16)
    fs.readSync(f.fd, buffer)
    if (job.bytes > 16 && (!job.size || job.bytes === job.size) && mp4(new Uint8Array(buffer))) {
      job.size = job.bytes
      job.state = '已完成'
    }
  } finally {
    fs.closeSync(f)
  }
}

function isValidTrack(path: string, expectedSize: number): boolean {
  if (!path || !fs.accessSync(path)) return false
  const f = fs.openSync(path, fs.OpenMode.READ_ONLY)
  try {
    const bytes = fs.statSync(f.fd).size
    if (bytes <= 16 || (expectedSize > 0 && bytes !== expectedSize)) return false
    const buffer = new ArrayBuffer(16)
    fs.readSync(f.fd, buffer)
    return isMediaHead(new Uint8Array(buffer))
  } finally {
    fs.closeSync(f)
  }
}

function headerValue(hdr: Object, lowerName: string): string {
  const fields = hdr as Record<string, Object>
  const keys = Object.keys(fields)
  for (let i = 0; i < keys.length; i++) {
    if (keys[i].toLowerCase() === lowerName) {
      const val = fields[keys[i]]
      return val !== undefined && val !== null ? String(val) : ''
    }
  }
  return ''
}

function appendHead(head: Uint8Array, chunk: Uint8Array): Uint8Array {
  if (head.length >= 16 || chunk.length === 0) return head
  const take = Math.min(16 - head.length, chunk.length)
  const merged = new Uint8Array(head.length + take)
  merged.set(head, 0)
  merged.set(chunk.subarray(0, take), head.length)
  return merged
}

async function track(ctx: common.UIAbilityContext, url: string, path: string, title: string, site: string): Promise<request.agent.Task> {
  return request.agent.create(ctx, {
    action: request.agent.Action.DOWNLOAD, mode: request.agent.Mode.BACKGROUND,
    url: url, saveas: path, overwrite: false, headers: headers(site),
    retry: site !== '快手', title: title
  })
}

export async function enqueue(ctx: common.UIAbilityContext, clip: Clip, jobs: Job[]): Promise<Job> {
  const job = new Job()
  job.title = clip.title
  job.quality = clip.quality
  job.site = clip.site
  job.cid = clip.danmaku === false ? 0 : clip.cid
  job.size = clip.size
  job.cover = clip.cover
  job.share = clip.share
  job.photoId = clip.photoId
  job.path = ctx.filesDir + '/downplay-' + Date.now() + (clip.audioOnly ? '.m4a' : '.mp4')
  hilog.info(domain, tag, 'enqueue site=%{public}s vhost=%{public}s ahost=%{public}s',
    clip.site, hostOf(clip.url), clip.audio ? hostOf(clip.audio) : '')
  pools.set(job.path, {
    v: clip.urls && clip.urls.length ? clip.urls.slice() : [clip.url],
    a: clip.audio ? (clip.audioUrls && clip.audioUrls.length ? clip.audioUrls.slice() : [clip.audio]) : [],
    vi: 0, ai: 0, agentRetries: 0, direct: false, recovering: false
  })
  if (clip.audio) {
    job.split = true
    job.vpath = job.path + '.v.m4s'
    job.apath = job.path + '.a.m4s'
    const video = await track(ctx, clip.url, job.vpath, clip.title.slice(0, 48), clip.site)
    const audio = await track(ctx, clip.audio, job.apath, clip.title.slice(0, 48), clip.site)
    job.id = video.tid
    job.aid = audio.tid
    try {
      save(ctx.filesDir, [job, ...jobs])
      await video.start()
      await audio.start()
    } catch (e) {
      await request.agent.remove(job.id).catch(() => {})
      await request.agent.remove(job.aid).catch(() => {})
      save(ctx.filesDir, jobs)
      throw new Error('启动失败，请检查存储空间后重试')
    }
  } else {
    const task = await track(ctx, clip.url, job.path, clip.title.slice(0, 48), clip.site)
    job.id = task.tid
    try {
      save(ctx.filesDir, [job, ...jobs])
      await task.start()
    } catch (e) {
      await request.agent.remove(job.id).catch(() => {})
      save(ctx.filesDir, jobs)
      throw new Error('启动失败，请检查存储空间后重试')
    }
  }
  if (job.cid) cacheComments(job).catch(() => {}) // Playback retries missing sidecars.
  return job
}

export async function cacheComments(job: Job): Promise<string> {
  const path = job.path + '.xml'
  if (await fs.access(path)) return fs.readText(path)
  const xml = await comments(job.cid)
  if (fs.accessSync(job.path)) write(path, xml)
  return xml
}

export function terminal(job: Job): boolean {
  return ['已完成', '下载失败', '文件异常', '合并失败'].includes(job.state)
}

function failed(state: request.agent.State): boolean {
  return state === request.agent.State.STOPPED || state === request.agent.State.FAILED ||
    state === request.agent.State.REMOVED
}

// Stream-copies both track files into one MP4 at the job path. Track files are deleted once
// the merged MP4 is verified; on failure they remain on disk so merge can be retried without re-downloading.
async function merge(job: Job): Promise<void> {
  job.state = '合并中'
  try {
    const result = await mux.remux(job.vpath, job.apath, job.path)
    if (!result.ok) throw new Error(result.error || '合并失败')
    const f = fs.openSync(job.path, fs.OpenMode.READ_ONLY)
    let bytes = 0
    let head = new Uint8Array(0)
    try {
      bytes = fs.statSync(f.fd).size
      const buffer = new ArrayBuffer(16)
      fs.readSync(f.fd, buffer)
      head = new Uint8Array(buffer)
    } finally {
      fs.closeSync(f)
    }
    if (!(bytes > 16) || !mp4(head)) throw new Error('合并结果不是有效的 MP4')
    job.bytes = bytes
    job.size = bytes
    job.state = '已完成'
    let cleaned = 0
    for (const p of [job.vpath, job.apath]) {
      try {
        if (p && fs.accessSync(p)) {
          fs.unlinkSync(p)
          cleaned++
        }
      } catch (cleanupErr) {
        hilog.warn(domain, tag, 'cleanup track failed: %{public}s', (cleanupErr as Error).message)
      }
    }
    hilog.info(domain, tag, 'merged video=%{public}s frames=%{public}d audio=%{public}s frames=%{public}d bytes=%{public}d cleaned=%{public}d',
      result.videoMime, result.videoFrames, result.audioMime, result.audioFrames, bytes, cleaned)
  } catch (e) {
    job.state = '合并失败'
    hilog.error(domain, tag, 'merge failed: %{public}s', (e as Error).message)
  }
}

export async function retryMerge(job: Job, onChange?: () => void): Promise<boolean> {
  if (!job.split || !job.vpath || !job.apath) return false
  if (!fs.accessSync(job.vpath) || !fs.accessSync(job.apath)) return false
  if (fs.statSync(job.vpath).size <= 16 || fs.statSync(job.apath).size <= 16) return false
  job.state = '合并中'
  if (onChange) onChange()
  await merge(job)
  if (onChange) onChange()
  return true
}

async function downloadStream(url: string, dest: string, site: string,
  onProgress: (got: number, total: number) => void): Promise<StreamResult> {
  let written = 0
  let expectedTotal = 0
  let head = new Uint8Array(0)
  let forceRange = needsRangeHost(url)
  if (fs.accessSync(dest)) fs.unlinkSync(dest)
  const maxAttempts = 3
  for (let attempt = 0; attempt < maxAttempts; attempt++) {
    const resumeOffset = written > 0 && expectedTotal > 0 && written < expectedTotal ? written : 0
    const sendRange = resumeOffset > 0 || forceRange
    const reqHeaders = headers(site)
    if (sendRange) {
      reqHeaders['Range'] = 'bytes=' + resumeOffset + '-'
    }
    const client = http.createHttp()
    let f = fs.openSync(dest, resumeOffset > 0
      ? (fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY)
      : (fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY))
    let writePos = resumeOffset
    let headersSeen = false
    let restarted = false
    let code = 0
    try {
      client.on('headersReceive', (hdr: Object) => {
        headersSeen = true
        const rangeHdr = headerValue(hdr, 'content-range')
        const lenHdr = headerValue(hdr, 'content-length')
        const rangeTotal = rangeHdr ? parseContentRangeTotal(rangeHdr) : 0
        const lenVal = lenHdr ? Number(lenHdr) : 0
        if (resumeOffset > 0) {
          const rangeStart = rangeHdr ? parseContentRangeStart(rangeHdr) : -1
          if (rangeStart === resumeOffset) {
            if (rangeTotal > 0) expectedTotal = rangeTotal
          } else {
            // Server ignored Range or returned a different offset; restart from 0 cleanly.
            fs.closeSync(f)
            f = fs.openSync(dest, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY)
            writePos = 0
            written = 0
            head = new Uint8Array(0)
            restarted = true
            expectedTotal = rangeTotal > 0 ? rangeTotal : (lenVal > 0 ? lenVal : 0)
          }
        } else {
          if (rangeTotal > 0) expectedTotal = rangeTotal
          else if (lenVal > 0) expectedTotal = lenVal
        }
      })
      client.on('dataReceive', (chunk: ArrayBuffer) => {
        if (chunk.byteLength > 0) {
          if (resumeOffset > 0 && !headersSeen && !restarted) {
            fs.closeSync(f)
            f = fs.openSync(dest, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY)
            writePos = 0
            written = 0
            head = new Uint8Array(0)
            restarted = true
          }
          const view = new Uint8Array(chunk)
          fs.writeSync(f.fd, chunk, { offset: writePos })
          writePos += chunk.byteLength
          written += chunk.byteLength
          if (writePos - chunk.byteLength < 16) {
            head = appendHead(head, view)
          }
          onProgress(written, expectedTotal)
        }
      })
      code = await client.requestInStream(url, {
        header: reqHeaders, usingCache: false, connectTimeout: 10000, readTimeout: 60000
      })
      hilog.info(domain, tag, 'direct host=%{public}s attempt=%{public}d code=%{public}d range=%{public}s bytes=%{public}d expected=%{public}d',
        hostOf(url), attempt + 1, code, sendRange ? reqHeaders['Range'] : '', written, expectedTotal)
      if (shouldRetryWithRange(site, code, sendRange, resumeOffset) && attempt < maxAttempts - 1) {
        forceRange = true
        written = 0
        expectedTotal = 0
        head = new Uint8Array(0)
        hilog.info(domain, tag, 'direct range-fallback host=%{public}s code=%{public}d', hostOf(url), code)
        continue
      }
      if (code !== 200 && code !== 206) throw new Error('HTTP ' + code)
      if (written > 0 && expectedTotal > 0 && written < expectedTotal && attempt < maxAttempts - 1) {
        continue
      }
      break
    } catch (e) {
      if ((code === 0 || code === 200 || code === 206) && written > 0 && expectedTotal > 0 && written < expectedTotal && attempt < maxAttempts - 1) {
        hilog.info(domain, tag, 'direct resume host=%{public}s offset=%{public}d/%{public}d', hostOf(url), written, expectedTotal)
        continue
      }
      throw e instanceof Error ? e : new Error(String(e))
    } finally {
      fs.closeSync(f)
      client.destroy()
    }
  }
  if (written <= 16) throw new Error('响应为空或过小 (' + written + 'B)')
  if (expectedTotal > 0 && written !== expectedTotal) throw new Error('下载不完整 (' + written + '/' + expectedTotal + ')')
  if (!isCompleteStream(written, expectedTotal, head)) throw new Error('响应不是有效的媒体文件')
  return { bytes: written, total: expectedTotal }
}

async function downloadAny(urls: string[], dest: string, site: string,
  onProgress: (got: number, total: number) => void): Promise<StreamResult> {
  let lastErr: Error = new Error('无可用地址')
  for (const u of urls.slice(0, 6)) {
    try {
      return await downloadStream(u, dest, site, onProgress)
    } catch (e) {
      lastErr = e as Error
      if (fs.accessSync(dest)) fs.unlinkSync(dest)
    }
  }
  throw lastErr
}

async function startDirect(job: Job, pool: TrackPool, onChange?: () => void): Promise<void> {
  pool.direct = true
  job.state = '下载中'
  job.bytes = 0
  if (onChange) onChange()
  try {
    if (job.id) await request.agent.remove(job.id).catch(() => {})
    if (job.aid) await request.agent.remove(job.aid).catch(() => {})
    if (job.split) {
      let vTotal = 0
      let aTotal = 0
      const vRes = await downloadAny(pool.v, job.vpath, job.site, (got: number, total: number) => {
        if (total > 0) vTotal = total
        job.bytes = got
        if (vTotal > 0) job.size = Math.max(job.size, vTotal)
      })
      const aRes = await downloadAny(pool.a, job.apath, job.site, (got: number, total: number) => {
        if (total > 0) aTotal = total
        job.bytes = vRes.bytes + got
        if (vTotal + aTotal > 0) job.size = vTotal + aTotal
      })
      job.bytes = vRes.bytes + aRes.bytes
      if (vRes.total > 0 && aRes.total > 0) job.size = vRes.total + aRes.total
      else if (job.size < job.bytes) job.size = job.bytes
      await merge(job)
    } else {
      const res = await downloadAny(pool.v, job.path, job.site, (got: number, total: number) => {
        job.bytes = got
        if (total > 0) job.size = total
      })
      job.bytes = res.bytes
      if (res.total > 0) job.size = res.total
      verify(job)
      if (job.state !== '已完成') {
        if (fs.accessSync(job.path)) fs.unlinkSync(job.path)
        job.state = '下载失败'
      }
    }
  } catch (e) {
    job.state = '下载失败'
    hilog.error(domain, tag, 'direct failed: %{public}s', (e as Error).message)
  } finally {
    pool.direct = false
    if (terminal(job)) pools.delete(job.path)
    if (onChange) onChange()
  }
}

async function recover(ctx: common.UIAbilityContext | undefined, job: Job, onChange?: () => void): Promise<boolean> {
  const pool = pools.get(job.path)
  if (!pool || pool.direct || pool.recovering) return false
  pool.recovering = true
  try {
    if (ctx && pool.agentRetries < 1 && (pool.v.length > 1 || pool.a.length > 1)) {
      pool.agentRetries++
      pool.vi = Math.min(pool.vi + 1, pool.v.length - 1)
      if (job.split && pool.a.length) pool.ai = Math.min(pool.ai + 1, pool.a.length - 1)
      const vUrl = pool.v[pool.vi]
      const aUrl = job.split ? pool.a[pool.ai] : ''
      try {
        if (job.id) await request.agent.remove(job.id).catch(() => {})
        if (job.aid) await request.agent.remove(job.aid).catch(() => {})
        for (const p of job.split ? [job.vpath, job.apath] : [job.path]) {
          if (p && fs.accessSync(p)) fs.unlinkSync(p)
        }
        if (job.split) {
          const video = await track(ctx, vUrl, job.vpath, job.title.slice(0, 48), job.site)
          const audio = await track(ctx, aUrl, job.apath, job.title.slice(0, 48), job.site)
          job.id = video.tid
          job.aid = audio.tid
          await video.start()
          await audio.start()
        } else {
          const task = await track(ctx, vUrl, job.path, job.title.slice(0, 48), job.site)
          job.id = task.tid
          await task.start()
        }
        job.bytes = 0
        job.state = '重试中'
        hilog.info(domain, tag, 'retry-agent vhost=%{public}s ahost=%{public}s', hostOf(vUrl), aUrl ? hostOf(aUrl) : '')
        if (onChange) onChange()
        return true
      } catch (e) {
        hilog.info(domain, tag, 'retry-agent failed: %{public}s', (e as Error).message)
      }
    }
    hilog.info(domain, tag, 'fallback-direct site=%{public}s', job.site)
    pool.direct = true
    startDirect(job, pool, onChange)
    return true
  } finally {
    pool.recovering = false
  }
}

async function refreshSplit(job: Job, ctx?: common.UIAbilityContext, onChange?: () => void): Promise<void> {
  try {
    const video = (await request.agent.show(job.id)).progress
    const audio = (await request.agent.show(job.aid)).progress
    job.bytes = video.processed + audio.processed
    const vExpected = video.sizes.length && video.sizes[0] > 0 ? video.sizes[0] : 0
    const aExpected = audio.sizes.length && audio.sizes[0] > 0 ? audio.sizes[0] : 0
    const size = vExpected + aExpected
    if (size > 0) job.size = size
    if (video.state === request.agent.State.COMPLETED && audio.state === request.agent.State.COMPLETED) {
      if (!isValidTrack(job.vpath, vExpected) || !isValidTrack(job.apath, aExpected)) {
        if (await recover(ctx, job, onChange)) return
        job.state = '下载失败'
      } else {
        await merge(job)
        if (job.state === '合并失败' && pools.has(job.path)) {
          await recover(ctx, job, onChange)
        }
      }
    } else if (failed(video.state) || failed(audio.state)) {
      if (await recover(ctx, job, onChange)) return
      job.state = '下载失败'
    } else if (video.state === request.agent.State.PAUSED || audio.state === request.agent.State.PAUSED) {
      job.state = '已暂停'
    } else if (video.state === request.agent.State.RUNNING || audio.state === request.agent.State.RUNNING) {
      job.state = '下载中'
    } else {
      job.state = '等待中'
    }
  } catch (e) {
    // Expired task records can still leave both complete track files on disk.
    if (fs.accessSync(job.vpath) && fs.accessSync(job.apath) &&
      fs.statSync(job.vpath).size > 16 && fs.statSync(job.apath).size > 16) await merge(job)
    else job.state = '状态未知'
  }
}

export async function refresh(job: Job, ctx?: common.UIAbilityContext, onChange?: () => void): Promise<void> {
  const pool = pools.get(job.path)
  if (terminal(job) || pool?.direct || pool?.recovering) return
  if (job.split) {
    await refreshSplit(job, ctx, onChange)
    return
  }
  try {
    const p = (await request.agent.show(job.id)).progress
    job.bytes = p.processed
    if (p.sizes.length && p.sizes[0] > 0) job.size = p.sizes[0]
    switch (p.state) {
      case request.agent.State.COMPLETED:
        verify(job)
        if (job.state !== '已完成' && await recover(ctx, job, onChange)) return
        break
      case request.agent.State.PAUSED: job.state = '已暂停'; break
      case request.agent.State.RUNNING: job.state = '下载中'; break
      case request.agent.State.RETRYING: job.state = '重试中'; break
      case request.agent.State.STOPPED:
      case request.agent.State.FAILED:
      case request.agent.State.REMOVED:
        if (await recover(ctx, job, onChange)) return
        job.state = '下载失败'
        break
      case request.agent.State.INITIALIZED: job.state = '待启动'; break
      default: job.state = '等待中'
    }
  } catch (e) {
    // Expired task records can leave a complete file on disk.
    if (job.size > 0 && fs.accessSync(job.path) && fs.statSync(job.path).size === job.size) verify(job)
    else job.state = '状态未知'
  }
}

export async function toggle(ctx: common.UIAbilityContext, job: Job): Promise<void> {
  if (job.split) {
    const video = await request.agent.getTask(ctx, job.id)
    const audio = await request.agent.getTask(ctx, job.aid)
    if (job.state === '已暂停') {
      await video.resume().catch(() => {})
      await audio.resume().catch(() => {})
    } else {
      await video.pause().catch(() => {})
      await audio.pause().catch(() => {})
    }
    return
  }
  const task = await request.agent.getTask(ctx, job.id)
  if (job.state === '已暂停') await task.resume()
  else if (job.state === '待启动') await task.start()
  else await task.pause()
}

export async function discard(job: Job): Promise<void> {
  pools.delete(job.path)
  try {
    await request.agent.remove(job.id)
    if (job.aid) await request.agent.remove(job.aid)
  } catch (e) {
    if (!terminal(job) && job.state !== '状态未知') throw new Error('请稍后重试')
  }
  for (const path of [job.path, job.path + '.xml', job.vpath, job.apath]) {
    if (path && fs.accessSync(path)) fs.unlinkSync(path)
  }
}
