import { useMemo, useState } from "react";
import type { ClipItemDTO, DeviceSummaryDTO } from "../types";
import {
  CheckIcon,
  ChevronDownIcon,
  ChevronUpIcon,
  ClipboardIcon,
  ExternalLinkIcon,
  FileIcon,
  FolderIcon,
  ImageIcon,
  LinkIcon,
  MonitorIcon,
  PinIcon,
  PlayIcon,
  SearchIcon,
  SmartphoneIcon,
  TrashIcon,
} from "./Icons";

type FilterMode = "all" | "pinned" | "media";

const REMOTE_RUN_VISIBLE_COUNT = 3;

interface ClipListProps {
  items: ClipItemDTO[];
  devices: DeviceSummaryDTO[];
  localDeviceId: string;
  copiedId: string | null;
  onCopy: (id: string) => void;
  onTogglePin: (id: string) => void;
  onDelete: (id: string) => void;
  onReveal: (id: string) => void;
  onOpenURL: (url: string) => void;
}

type RenderEntry =
  | { type: "item"; item: ClipItemDTO }
  | {
      type: "folded-pill";
      runKey: string;
      deviceID: string;
      deviceName: string;
      hiddenCount: number;
      expanded: boolean;
    };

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

function isPhoneDeviceName(name: string): boolean {
  return /(iphone|ipad|android|pixel|galaxy|xiaomi|redmi|huawei|mate|pura|oppo|vivo|oneplus|harmony|phone)/i.test(
    name,
  );
}

function DeviceGlyph({ name, isLocal, size = 11 }: { name: string; isLocal: boolean; size?: number }) {
  if (!isLocal && isPhoneDeviceName(name)) {
    return <SmartphoneIcon size={size} />;
  }
  return <MonitorIcon size={size} />;
}

export function ClipList({
  items,
  devices,
  localDeviceId,
  copiedId,
  onCopy,
  onTogglePin,
  onDelete,
  onReveal,
  onOpenURL,
}: ClipListProps) {
  const [query, setQuery] = useState("");
  const [filter, setFilter] = useState<FilterMode>("all");
  const [selectedDevice, setSelectedDevice] = useState<string>("all");
  const [expandedRuns, setExpandedRuns] = useState<Record<string, boolean>>({});

  const normalizedLocalId = localDeviceId.trim().toLowerCase();

  const deviceOptions = useMemo<DeviceSummaryDTO[]>(() => {
    let base: DeviceSummaryDTO[];
    if (devices && devices.length > 0) {
      base = devices;
    } else {
      const map = new Map<string, DeviceSummaryDTO>();
      for (const it of items) {
        const key = it.originDeviceID.trim().toLowerCase();
        if (!key) continue;
        const existing = map.get(key);
        if (existing) {
          existing.itemCount += 1;
          if (it.createdAt > existing.lastSeenAt) {
            existing.lastSeenAt = it.createdAt;
            if (it.originDeviceName) existing.deviceName = it.originDeviceName;
          }
        } else {
          map.set(key, {
            deviceID: it.originDeviceID,
            deviceName: it.originDeviceName || it.originDeviceID,
            itemCount: 1,
            lastSeenAt: it.createdAt,
            isLocal: key === normalizedLocalId,
          });
        }
      }
      base = Array.from(map.values()).sort((a, b) => b.lastSeenAt.localeCompare(a.lastSeenAt));
    }

    // Place local device first after "全部设备", followed by remote peers by recency.
    const localList = base.filter(
      (d) => d.isLocal || d.deviceID.trim().toLowerCase() === normalizedLocalId,
    );
    const remoteList = base.filter(
      (d) => !d.isLocal && d.deviceID.trim().toLowerCase() !== normalizedLocalId,
    );
    return [...localList, ...remoteList];
  }, [devices, items, normalizedLocalId]);

  const effectiveDevice = useMemo(() => {
    if (selectedDevice === "all") return "all";
    const exists = deviceOptions.some(
      (d) => d.deviceID.trim().toLowerCase() === selectedDevice.trim().toLowerCase(),
    );
    return exists ? selectedDevice : "all";
  }, [selectedDevice, deviceOptions]);

  const filtered = useMemo(() => {
    const q = query.trim().toLowerCase();
    const devNeedle = effectiveDevice === "all" ? "" : effectiveDevice.trim().toLowerCase();
    return items.filter((item) => {
      if (devNeedle && item.originDeviceID.trim().toLowerCase() !== devNeedle) {
        return false;
      }
      if (filter === "pinned" && !item.isPinned) return false;
      if (
        filter === "media" &&
        item.kind !== "image" &&
        item.kind !== "video" &&
        item.kind !== "file"
      ) {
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
  }, [items, query, filter, effectiveDevice]);

  // Smart Remote Run Folding: in unfiltered "全部设备" view (no search query, device = all, filter = all),
  // collapse consecutive unpinned runs of >3 items from the same remote device.
  const renderEntries = useMemo<RenderEntry[]>(() => {
    const allowFolding =
      effectiveDevice === "all" && filter === "all" && query.trim() === "";
    if (!allowFolding) {
      return filtered.map((item) => ({ type: "item", item }));
    }

    const entries: RenderEntry[] = [];
    let i = 0;
    while (i < filtered.length) {
      const cur = filtered[i];
      const isLocal = cur.originDeviceID.trim().toLowerCase() === normalizedLocalId;
      if (cur.isPinned || isLocal || !cur.originDeviceID) {
        entries.push({ type: "item", item: cur });
        i += 1;
        continue;
      }

      const runDevKey = cur.originDeviceID.trim().toLowerCase();
      let j = i + 1;
      while (
        j < filtered.length &&
        !filtered[j].isPinned &&
        filtered[j].originDeviceID.trim().toLowerCase() === runDevKey
      ) {
        j += 1;
      }

      const runLen = j - i;
      if (runLen <= REMOTE_RUN_VISIBLE_COUNT) {
        for (let k = i; k < j; k += 1) {
          entries.push({ type: "item", item: filtered[k] });
        }
      } else {
        const hiddenCount = runLen - REMOTE_RUN_VISIBLE_COUNT;
        const runKey = `${runDevKey}:${filtered[i + REMOTE_RUN_VISIBLE_COUNT].id}`;
        const expanded = Boolean(expandedRuns[runKey]);
        const visibleEnd = expanded ? j : i + REMOTE_RUN_VISIBLE_COUNT;
        for (let k = i; k < visibleEnd; k += 1) {
          entries.push({ type: "item", item: filtered[k] });
        }
        entries.push({
          type: "folded-pill",
          runKey,
          deviceID: cur.originDeviceID,
          deviceName: cur.originDeviceName || cur.originDeviceID,
          hiddenCount,
          expanded,
        });
      }
      i = j;
    }
    return entries;
  }, [filtered, effectiveDevice, filter, query, normalizedLocalId, expandedRuns]);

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

      {deviceOptions.length > 0 && (
        <div className="device-filter-bar" role="tablist" aria-label="来源设备筛选">
          <button
            type="button"
            role="tab"
            aria-selected={effectiveDevice === "all"}
            className={`device-chip ${effectiveDevice === "all" ? "active" : ""}`}
            onClick={() => setSelectedDevice("all")}
          >
            <span>全部设备</span>
            <span className="device-chip-count">{items.length}</span>
          </button>

          {deviceOptions.map((dev) => {
            const isLocal =
              dev.isLocal || dev.deviceID.trim().toLowerCase() === normalizedLocalId;
            const active =
              effectiveDevice !== "all" &&
              effectiveDevice.trim().toLowerCase() === dev.deviceID.trim().toLowerCase();
            return (
              <button
                key={dev.deviceID}
                type="button"
                role="tab"
                aria-selected={active}
                className={`device-chip ${isLocal ? "local" : ""} ${active ? "active" : ""}`}
                onClick={() => setSelectedDevice(dev.deviceID)}
                title={isLocal ? `本机（${dev.deviceName}）` : dev.deviceName}
              >
                <DeviceGlyph name={dev.deviceName} isLocal={isLocal} size={11} />
                <span className="device-chip-name">{isLocal ? "本机" : dev.deviceName}</span>
                <span className="device-chip-count">{dev.itemCount}</span>
              </button>
            );
          })}
        </div>
      )}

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
            {renderEntries.map((entry) => {
              if (entry.type === "folded-pill") {
                return (
                  <div key={entry.runKey} className="folded-run-pill">
                    <button
                      type="button"
                      className="folded-run-toggle"
                      onClick={() =>
                        setExpandedRuns((prev) => ({
                          ...prev,
                          [entry.runKey]: !prev[entry.runKey],
                        }))
                      }
                    >
                      {entry.expanded ? <ChevronUpIcon size={12} /> : <ChevronDownIcon size={12} />}
                      <span>
                        {entry.expanded
                          ? `收起来自 ${entry.deviceName} 的 ${entry.hiddenCount} 条`
                          : `来自 ${entry.deviceName} 的另外 ${entry.hiddenCount} 条 · 展开`}
                      </span>
                    </button>
                    <button
                      type="button"
                      className="folded-run-filter"
                      onClick={() => setSelectedDevice(entry.deviceID)}
                      title={`仅显示来自 ${entry.deviceName} 的记录`}
                    >
                      仅看此设备
                    </button>
                  </div>
                );
              }

              const { item } = entry;
              const isCopied = copiedId === item.id;
              const tag = kindLabel(item.kind);
              const isMedia = item.kind === "image" || item.kind === "video";
              const isLocal =
                item.originDeviceID.trim().toLowerCase() === normalizedLocalId;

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
                        <span
                          className={`device-badge ${isLocal ? "local" : "remote"}`}
                          title={item.originDeviceName}
                        >
                          <DeviceGlyph
                            name={item.originDeviceName}
                            isLocal={isLocal}
                            size={10}
                          />
                          <span>{isLocal ? "本机" : item.originDeviceName}</span>
                        </span>
                        <span>·</span>
                        <span>{formatItemTime(item.createdAt)}</span>
                        {isCopied && (
                          <>
                            <span>·</span>
                            <span
                              style={{
                                color: "var(--green)",
                                display: "inline-flex",
                                alignItems: "center",
                                gap: 2,
                              }}
                            >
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
