import { useEffect, useRef, useState } from 'react'
import { createPortal } from 'react-dom'
import { ExternalLink, FileText, Film, Link2, Pencil, Play, X } from 'lucide-react'
import { imageUrl } from '@/components/image'
import { cn } from '@/lib/cn'
import { enterModal, exitModal, isTopModal } from '@/lib/modal'
import { isVideoAttachment, type Attachment } from '@/lib/types'

/**
 * 附件卡片：文档（PDF / DOCX）、视频（MP4 / MOV / WebM）和链接三种形态共用一块。
 *
 * 视觉刻意和手机端保持一致 —— 家长在电脑上布置的作业，孩子平板上看到的是
 * 同一种视觉层次：
 *  - 文档/链接：单行卡片；
 *  - 视频：列表摘要与编辑区显示紧凑播放卡（点击弹灯箱播放器预览），
 *    详情抽屉里直接内嵌 `<video controls>` 原地播放（走腾讯云 COS Range 分段流式播放，
 *    避免 COS 默认域名 `Content-Disposition: attachment` 导致新标签页直接变下载）。
 */

export function formatBytes(bytes: number): string {
  if (!bytes || bytes <= 0) return ''
  if (bytes < 1024) return `${bytes} B`
  if (bytes < 1024 * 1024) {
    const kb = bytes / 1024
    return kb < 10 ? `${kb.toFixed(1)} KB` : `${Math.round(kb)} KB`
  }
  return `${(bytes / 1048576).toFixed(1)} MB`
}

export function formatVideoDuration(seconds?: number): string {
  if (!seconds || !Number.isFinite(seconds) || seconds <= 0) return ''
  const total = Math.round(seconds)
  const h = Math.floor(total / 3600)
  const m = Math.floor((total % 3600) / 60)
  const s = total % 60
  const mm = String(m).padStart(2, '0')
  const ss = String(s).padStart(2, '0')
  return h > 0 ? `${h}:${mm}:${ss}` : `${mm}:${ss}`
}

function kindLabel(a: Attachment): string {
  const n = `${a.mime} ${a.name}`.toLowerCase()
  if (isVideoAttachment(a)) {
    const parts = ['视频']
    const dur = formatVideoDuration(a.duration)
    if (dur) parts.push(dur)
    const size = formatBytes(a.size)
    if (size) parts.push(size)
    return parts.join(' · ')
  }
  let type = '文件'
  if (n.includes('pdf')) type = 'PDF'
  else if (n.includes('doc')) type = 'DOCX'
  const size = formatBytes(a.size)
  return size ? `${type} · ${size}` : type
}

function openExternal(attachment: Attachment): void {
  const href = attachment.kind === 'link'
    ? attachment.url
    : attachment.key
      ? imageUrl(attachment.key)
      : ''
  if (!href) return
  // noopener：别把 window.opener 交给第三方页面
  window.open(href, '_blank', 'noopener,noreferrer')
}

function VideoModal({
  src,
  title,
  onClose,
}: {
  src: string
  title: string
  onClose: () => void
}) {
  const token = useRef(Symbol('video-modal')).current

  useEffect(() => {
    enterModal(token)
    return () => exitModal(token)
  }, [token])

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key !== 'Escape' || !isTopModal(token)) return
      onClose()
    }
    document.addEventListener('keydown', onKey)
    return () => document.removeEventListener('keydown', onKey)
  }, [onClose, token])

  return createPortal(
    <div
      className="fixed inset-0 z-[70] flex items-center justify-center bg-black/80 p-4 backdrop-blur-xs"
      role="dialog"
      aria-modal="true"
      aria-label={title || '视频播放'}
      onClick={onClose}
    >
      <div
        className="relative flex w-full max-w-[880px] flex-col overflow-hidden rounded-xl border border-white/10 bg-black shadow-2xl"
        onClick={(e) => e.stopPropagation()}
      >
        <div className="flex items-center justify-between gap-3 border-b border-white/10 px-4 py-2.5 text-white">
          <div className="flex min-w-0 items-center gap-2">
            <Film className="size-4 shrink-0 text-white/75" />
            <span className="truncate text-[13px] font-medium">
              {title || '视频播放'}
            </span>
          </div>
          <button
            type="button"
            aria-label="关闭视频播放"
            onClick={onClose}
            className="flex size-7 shrink-0 items-center justify-center rounded-md text-white/75 transition-colors hover:bg-white/10 hover:text-white"
          >
            <X className="size-4" />
          </button>
        </div>
        <video
          src={src}
          controls
          autoPlay
          playsInline
          preload="metadata"
          className="max-h-[78vh] w-full bg-black"
        />
      </div>
    </div>,
    document.body,
  )
}

export function AttachmentCard({
  attachment,
  onRemove,
  onEdit,
  compact = false,
  previewUrl,
  posterUrl,
  progress,
}: {
  attachment: Attachment
  /** 传了才显示删除按钮；详情页和摘要里不给删 */
  onRemove?: () => void
  /** 编辑页链接卡片可选的微调标题/简介回调 */
  onEdit?: () => void
  compact?: boolean
  /** 编辑页本地视频尚未传完时也可提前预览的 blob URL */
  previewUrl?: string
  /** 编辑页本地刚提取的视频封面 blob URL */
  posterUrl?: string
  /** 上传进度 0-100（仅上传中显示进度条） */
  progress?: number
}) {
  const [videoOpen, setVideoOpen] = useState(false)
  const [linkImgBroken, setLinkImgBroken] = useState(false)
  const [posterBroken, setPosterBroken] = useState(false)

  useEffect(() => {
    setLinkImgBroken(false)
  }, [attachment.image])

  const posterSrc = posterUrl || (attachment.posterKey ? imageUrl(attachment.posterKey) : '')
  useEffect(() => {
    setPosterBroken(false)
  }, [posterSrc])

  const isLink = attachment.kind === 'link'
  const isVideo = isVideoAttachment(attachment)
  const videoSrc = isVideo
    ? previewUrl || (attachment.key ? imageUrl(attachment.key) : '')
    : ''

  const title = isLink
    ? attachment.title || attachment.site || attachment.url
    : attachment.name || (isVideo ? '未命名视频' : '未命名文件')

  const siteLabel = isLink
    ? attachment.site || (() => {
        try {
          return new URL(attachment.url).hostname
        } catch {
          return attachment.url
        }
      })()
    : ''

  const meta = isLink ? siteLabel : kindLabel(attachment)

  const uploading = typeof progress === 'number' && progress < 100
  const enabled = isLink
    ? Boolean(attachment.url)
    : isVideo
      ? Boolean(videoSrc)
      : Boolean(attachment.key)

  // 详情抽屉里的视频：直接内嵌播放器并挂首帧封面 poster，点一下就能播
  if (isVideo && !compact && !onRemove && videoSrc) {
    return (
      <div className="overflow-hidden rounded-xl border border-line bg-surface">
        <div className="flex items-center gap-2.5 border-b border-line px-3 py-2">
          <span className="flex size-8 shrink-0 items-center justify-center rounded-md bg-primary-soft text-primary-soft-fg">
            <Film className="size-4" />
          </span>
          <div className="min-w-0 flex-1">
            <p className="truncate text-[13px] font-medium text-fg" title={title}>
              {title}
            </p>
            <p className="truncate text-[11.5px] text-subtle">{meta}</p>
          </div>
          {attachment.key ? (
            <button
              type="button"
              title="下载视频原文件"
              aria-label="下载视频原文件"
              className="flex size-7 shrink-0 items-center justify-center rounded-md text-subtle transition-colors hover:bg-surface-3 hover:text-fg"
              onClick={() => openExternal(attachment)}
            >
              <ExternalLink className="size-3.5" />
            </button>
          ) : null}
        </div>
        <video
          src={videoSrc}
          poster={posterSrc && !posterBroken ? posterSrc : undefined}
          controls
          playsInline
          preload="metadata"
          className="block max-h-[360px] w-full bg-black"
        />
      </div>
    )
  }

  const handleOpen = () => {
    if (!enabled) return
    if (isVideo) {
      setVideoOpen(true)
      return
    }
    openExternal(attachment)
  }

  // 微信分享卡风格链接卡片（有封面图或简介时启用）
  const hasLinkImage = isLink && Boolean(attachment.image) && !linkImgBroken
  const hasLinkDesc = isLink && Boolean(attachment.desc)
  if (isLink && (hasLinkImage || hasLinkDesc)) {
    const descIncludesSite = hasLinkDesc && Boolean(siteLabel) && attachment.desc.includes(siteLabel)
    const showSiteLine = !hasLinkDesc || (!compact && !descIncludesSite)

    return (
      <div
        className={cn(
          'group relative overflow-hidden rounded-lg border border-line bg-surface px-3',
          compact ? 'py-2' : 'py-2.5',
          enabled && 'cursor-pointer transition-colors hover:border-line-strong',
        )}
        role={enabled ? 'button' : undefined}
        tabIndex={enabled ? 0 : undefined}
        onClick={handleOpen}
        onKeyDown={(e) => {
          if (enabled && (e.key === 'Enter' || e.key === ' ')) {
            e.preventDefault()
            handleOpen()
          }
        }}
        title={attachment.url}
      >
        <div className="flex items-start justify-between gap-2">
          <p
            className={cn(
              'line-clamp-2 flex-1 font-semibold leading-[1.35] text-fg',
              compact ? 'text-[13px]' : 'text-[13.5px]',
            )}
          >
            {title}
          </p>
          {onEdit || onRemove ? (
            <div
              className="flex shrink-0 items-center gap-0.5 opacity-0 transition-opacity group-hover:opacity-100 focus-within:opacity-100"
              onClick={(e) => e.stopPropagation()}
            >
              {onEdit ? (
                <button
                  type="button"
                  aria-label="编辑链接标题与简介"
                  title="编辑标题与简介"
                  className="flex size-6 items-center justify-center rounded text-subtle hover:bg-surface-3 hover:text-fg"
                  onClick={onEdit}
                >
                  <Pencil className="size-3" />
                </button>
              ) : null}
              {onRemove ? (
                <button
                  type="button"
                  aria-label="移除这个附件"
                  title="移除"
                  className="flex size-6 items-center justify-center rounded text-subtle hover:bg-surface-3 hover:text-danger-fg"
                  onClick={onRemove}
                >
                  <X className="size-3.5" />
                </button>
              ) : null}
            </div>
          ) : null}
        </div>

        <div className="mt-1.5 flex items-start gap-2.5">
          <div className="min-w-0 flex-1">
            {hasLinkDesc ? (
              <p
                className={cn(
                  'line-clamp-2 leading-[1.4] text-muted',
                  compact ? 'text-[11.5px]' : 'text-[12px]',
                )}
              >
                {attachment.desc}
              </p>
            ) : null}
            {showSiteLine ? (
              <p className="mt-1 flex items-center gap-1 truncate text-[11px] text-subtle">
                <Link2 className="size-3 shrink-0" />
                <span className="truncate">{siteLabel}</span>
              </p>
            ) : null}
          </div>

          {hasLinkImage ? (
            <img
              src={attachment.image}
              alt=""
              referrerPolicy="no-referrer"
              loading="lazy"
              onError={() => setLinkImgBroken(true)}
              className={cn(
                'shrink-0 rounded-md border border-line bg-surface-2 object-cover',
                compact ? 'size-12' : 'size-14',
              )}
            />
          ) : null}
        </div>
      </div>
    )
  }

  // 视频紧凑/编辑预览卡：左侧 16:10 封面缩略图 + 居中播放钮 + 时长角标
  if (isVideo) {
    const durLabel = formatVideoDuration(attachment.duration)
    return (
      <>
        <div
          className={cn(
            'group relative flex items-center gap-2.5 overflow-hidden rounded-lg border border-line bg-surface px-2.5',
            compact ? 'py-1.5' : 'py-2',
            enabled && 'cursor-pointer transition-colors hover:border-line-strong',
          )}
          role={enabled ? 'button' : undefined}
          tabIndex={enabled ? 0 : undefined}
          onClick={handleOpen}
          onKeyDown={(e) => {
            if (enabled && (e.key === 'Enter' || e.key === ' ')) {
              e.preventDefault()
              handleOpen()
            }
          }}
          title={attachment.name}
        >
          <div
            className={cn(
              'relative shrink-0 overflow-hidden rounded-md bg-gradient-to-br from-slate-800 to-slate-700',
              compact ? 'h-[46px] w-[78px]' : 'h-[54px] w-[92px]',
            )}
          >
            {posterSrc && !posterBroken ? (
              <img
                src={posterSrc}
                alt=""
                loading="lazy"
                onError={() => setPosterBroken(true)}
                className="size-full object-cover"
              />
            ) : (
              <span className="flex size-full items-center justify-center text-white/25">
                <Film className="size-5" />
              </span>
            )}
            <span className="pointer-events-none absolute inset-0 bg-black/15" />
            <span className="pointer-events-none absolute inset-0 flex items-center justify-center">
              <span className="flex size-6 items-center justify-center rounded-full border border-white/50 bg-black/55 text-white shadow-xs">
                <Play className="ml-0.5 size-3 fill-current" />
              </span>
            </span>
            {durLabel ? (
              <span className="pointer-events-none absolute bottom-1 right-1 rounded bg-black/70 px-1 py-px font-mono text-[9.5px] leading-tight text-white tabular-nums">
                {durLabel}
              </span>
            ) : null}
          </div>

          <div className="min-w-0 flex-1">
            <p className="truncate text-[13px] font-medium text-fg">{title}</p>
            <p className="truncate text-[11.5px] text-subtle">
              {uploading
                ? `上传中 ${progress}% · ${meta}`
                : !enabled
                  ? '还没传完'
                  : meta}
            </p>
          </div>

          {onRemove ? (
            <button
              type="button"
              aria-label="移除这个附件"
              className="flex size-6 shrink-0 items-center justify-center rounded text-subtle opacity-0 transition-opacity hover:bg-surface-3 hover:text-danger-fg group-hover:opacity-100"
              onClick={(e) => {
                e.stopPropagation()
                onRemove()
              }}
            >
              <X className="size-3.5" />
            </button>
          ) : enabled ? (
            <Play className="size-3.5 shrink-0 text-subtle" />
          ) : null}

          {uploading ? (
            <span
              className="pointer-events-none absolute inset-x-0 bottom-0 h-[2px] bg-primary/15"
              aria-hidden
            >
              <span
                className="block h-full bg-primary transition-[width] duration-150"
                style={{ width: `${Math.max(4, progress)}%` }}
              />
            </span>
          ) : null}
        </div>

        {videoOpen && videoSrc ? (
          <VideoModal
            src={videoSrc}
            title={title}
            onClose={() => setVideoOpen(false)}
          />
        ) : null}
      </>
    )
  }

  return (
    <div
      className={cn(
        'group relative flex items-center gap-2.5 overflow-hidden rounded-lg border border-line bg-surface px-2.5',
        compact ? 'py-1.5' : 'py-2',
        enabled && 'cursor-pointer transition-colors hover:border-line-strong',
      )}
      role={enabled ? 'button' : undefined}
      tabIndex={enabled ? 0 : undefined}
      onClick={handleOpen}
      onKeyDown={(e) => {
        if (enabled && (e.key === 'Enter' || e.key === ' ')) {
          e.preventDefault()
          handleOpen()
        }
      }}
      title={isLink ? attachment.url : attachment.name}
    >
      <span
        className={cn(
          'flex shrink-0 items-center justify-center rounded-md',
          compact ? 'size-7' : 'size-9',
          isLink
            ? 'bg-primary-soft text-primary-soft-fg'
            : 'bg-surface-3 text-muted',
        )}
      >
        {isLink ? (
          <Link2 className={compact ? 'size-3.5' : 'size-4'} />
        ) : (
          <FileText className={compact ? 'size-3.5' : 'size-4'} />
        )}
      </span>

      <div className="min-w-0 flex-1">
        <p className="truncate text-[13px] font-medium text-fg">{title}</p>
        <p className="truncate text-[11.5px] text-subtle">
          {uploading
            ? `上传中 ${progress}% · ${meta}`
            : !enabled
              ? '还没传完'
              : meta}
        </p>
      </div>

      {onEdit || onRemove ? (
        <div
          className="flex shrink-0 items-center gap-0.5 opacity-0 transition-opacity group-hover:opacity-100 focus-within:opacity-100"
          onClick={(e) => e.stopPropagation()}
        >
          {onEdit && isLink ? (
            <button
              type="button"
              aria-label="编辑链接标题与简介"
              title="编辑标题与简介"
              className="flex size-6 items-center justify-center rounded text-subtle hover:bg-surface-3 hover:text-fg"
              onClick={onEdit}
            >
              <Pencil className="size-3" />
            </button>
          ) : null}
          {onRemove ? (
            <button
              type="button"
              aria-label="移除这个附件"
              className="flex size-6 items-center justify-center rounded text-subtle hover:bg-surface-3 hover:text-danger-fg"
              onClick={onRemove}
            >
              <X className="size-3.5" />
            </button>
          ) : null}
        </div>
      ) : enabled ? (
        <ExternalLink className="size-3.5 shrink-0 text-subtle" />
      ) : null}

      {uploading ? (
        <span
          className="pointer-events-none absolute inset-x-0 bottom-0 h-[2px] bg-primary/15"
          aria-hidden
        >
          <span
            className="block h-full bg-primary transition-[width] duration-150"
            style={{ width: `${Math.max(4, progress)}%` }}
          />
        </span>
      ) : null}
    </div>
  )
}

/**
 * 一列附件卡片。
 *
 * `max` 只给列表摘要用：卡片上露前两个，剩下的折成一行「还有 N 个」，
 * 免得一条作业把整个列表撑长。详情页传 undefined，全量铺开。
 */
export function AttachmentList({
  attachments,
  max,
  compact = false,
  onRemove,
}: {
  attachments: (Attachment & { posterPreviewUrl?: string; previewUrl?: string })[]
  max?: number
  compact?: boolean
  onRemove?: (index: number) => void
}) {
  if (!attachments.length) return null
  const limit = max ?? attachments.length
  const shown = attachments.slice(0, limit)
  const rest = attachments.length - shown.length

  return (
    <div className={cn('flex flex-col', compact ? 'gap-1.5' : 'gap-2')}>
      {shown.map((a, i) => (
        <AttachmentCard
          key={a.id || `${a.kind}-${i}`}
          attachment={a}
          compact={compact}
          previewUrl={a.previewUrl}
          posterUrl={a.posterPreviewUrl}
          onRemove={onRemove ? () => onRemove(i) : undefined}
        />
      ))}
      {rest > 0 ? (
        <span className="pl-1 text-[11.5px] text-subtle">还有 {rest} 个附件</span>
      ) : null}
    </div>
  )
}
