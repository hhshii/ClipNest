import { useMemo, useState } from "react";
import type { ClipItemDTO } from "../types";
import {
  CheckIcon,
  ClipboardIcon,
  ExternalLinkIcon,
  FileIcon,
  FolderIcon,
  ImageIcon,
  LinkIcon,
  PinIcon,
  PlayIcon,
  SearchIcon,
  TrashIcon,
} from "./Icons";

type FilterMode = "all" | "pinned" | "media";

interface ClipListProps {
  items: ClipItemDTO[];
  copiedId: string | null;
  onCopy: (id: string) => void;
  onTogglePin: (id: string) => void;
  onDelete: (id: string) => void;
  onReveal: (id: string) => void;
  onOpenURL: (url: string) => void;
}

function formatItemTime(iso: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "";
  const now = new Date();
  const sameDay =
    date.getFullYear() === now.getFullYear() &&
    date.getMonth() === now.getMonth() &&
    date.getDate() === now.getDate();
  if (sameDay) {
    return date.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
  }
  return date.toLocaleDateString([], { month: "short", day: "numeric" });
}

function kindLabel(kind: ClipItemDTO["kind"]): string | null {
  switch (kind) {
    case "url":
      return "链接";
    case "color":
      return "颜色";
    case "image":
      return "图片";
    case "video":
      return "视频";
    case "file":
      return "文件";
    default:
      return null;
  }
}

export function ClipList({
  items,
  copiedId,
  onCopy,
  onTogglePin,
  onDelete,
  onReveal,
  onOpenURL,
}: ClipListProps) {
  const [query, setQuery] = useState("");
  const [filter, setFilter] = useState<FilterMode>("all");

  const filtered = useMemo(() => {
    const q = query.trim().toLowerCase();
    return items.filter((item) => {
      if (filter === "pinned" && !item.isPinned) return false;
      if (filter === "media" && item.kind !== "image" && item.kind !== "video" && item.kind !== "file") {
        return false;
      }
      if (!q) return true;
      return (
        item.displayPreview.toLowerCase().includes(q) ||
        (item.text?.toLowerCase().includes(q) ?? false) ||
        (item.mediaFileName?.toLowerCase().includes(q) ?? false) ||
        item.originDeviceName.toLowerCase().includes(q)
      );
    });
  }, [items, query, filter]);

  return (
    <div className="main-content">
      <div className="toolbar">
        <div className="search-wrap">
          <span className="search-icon">
            <SearchIcon size={13} />
          </span>
          <input
            type="text"
            className="search-input"
            placeholder="搜索历史记录或来源设备…"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
          />
        </div>

        <div className="filter-tabs" role="tablist" aria-label="筛选类型">
          {(
            [
              ["all", "全部"],
              ["pinned", "收藏"],
              ["media", "媒体"],
            ] as const
          ).map(([id, label]) => (
            <button
              key={id}
              type="button"
              role="tab"
              aria-selected={filter === id}
              className={`filter-tab ${filter === id ? "active" : ""}`}
              onClick={() => setFilter(id)}
            >
              {label}
            </button>
          ))}
        </div>
      </div>

      {filtered.length === 0 ? (
        <div className="empty-state">
          <div className="empty-icon">
            <ClipboardIcon size={19} />
          </div>
          <p>
            {items.length === 0
              ? "暂无记录，复制文字、截图或在文件管理器复制图片/视频即可自动同步。"
              : "没有匹配的剪贴板记录。"}
          </p>
        </div>
      ) : (
        <div className="scroll-area">
          <div className="clip-list">
            {filtered.map((item) => {
              const isCopied = copiedId === item.id;
              const tag = kindLabel(item.kind);
              const isMedia = item.kind === "image" || item.kind === "video";

              return (
                <div
                  key={item.id}
                  className={`clip-card ${isCopied ? "copied" : ""}`}
                >
                  <button
                    type="button"
                    className="clip-main"
                    onClick={() => onCopy(item.id)}
                    title="点击复制到系统剪贴板"
                  >
                    {isMedia && (
                      <div className="media-thumb">
                        {item.thumbnailDataUrl ? (
                          <img src={item.thumbnailDataUrl} alt={item.mediaFileName || "媒体预览"} />
                        ) : (
                          <ImageIcon size={16} />
                        )}
                        {item.kind === "video" && (
                          <span className="video-badge-overlay">
                            <PlayIcon size={16} />
                          </span>
                        )}
                      </div>
                    )}

                    {item.kind === "color" && (
                      <div
                        className="color-swatch"
                        style={{ backgroundColor: item.text || "#3B76F6" }}
                      />
                    )}

                    {item.kind === "url" && (
                      <div className="kind-glyph">
                        <LinkIcon size={14} />
                      </div>
                    )}

                    {item.kind === "file" && (
                      <div className="kind-glyph file">
                        <FileIcon size={14} />
                      </div>
                    )}

                    <div className="clip-body">
                      <div
                        className={`clip-preview ${item.kind === "color" ? "mono" : ""}`}
                      >
                        {item.displayPreview}
                      </div>
                      <div className="clip-meta">
                        {tag && <span className="kind-tag">{tag}</span>}
                        <span>{item.originDeviceName}</span>
                        <span>·</span>
                        <span>{formatItemTime(item.createdAt)}</span>
                        {isCopied && (
                          <>
                            <span>·</span>
                            <span style={{ color: "var(--green)", display: "inline-flex", alignItems: "center", gap: 2 }}>
                              <CheckIcon size={11} /> 已复制
                            </span>
                          </>
                        )}
                      </div>
                    </div>
                  </button>

                  <div className="clip-actions">
                    {item.kind === "url" && item.text && (
                      <button
                        type="button"
                        className="clip-action-btn"
                        onClick={() => onOpenURL(item.text!)}
                        title="在浏览器中打开"
                      >
                        <ExternalLinkIcon size={13} />
                      </button>
                    )}

                    {item.hasLocalMedia && (
                      <button
                        type="button"
                        className="clip-action-btn"
                        onClick={() => onReveal(item.id)}
                        title="在文件管理器中显示"
                      >
                        <FolderIcon size={13} />
                      </button>
                    )}

                    <button
                      type="button"
                      className={`clip-action-btn ${item.isPinned ? "pinned" : ""}`}
                      onClick={() => onTogglePin(item.id)}
                      title={item.isPinned ? "取消收藏" : "置顶收藏"}
                    >
                      <PinIcon size={13} filled={item.isPinned} />
                    </button>

                    <button
                      type="button"
                      className="clip-action-btn delete"
                      onClick={() => onDelete(item.id)}
                      title="删除记录"
                    >
                      <TrashIcon size={13} />
                    </button>
                  </div>
                </div>
              );
            })}
          </div>
        </div>
      )}
    </div>
  );
}
