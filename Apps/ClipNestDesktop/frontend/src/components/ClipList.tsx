import { memo, useMemo, useState } from "react";
import type { ClipItemDTO, ClipKind, DeviceSummaryDTO } from "../types";
import {
  CheckIcon, ChevronDownIcon, ChevronUpIcon, ClipboardIcon, ExternalLinkIcon, FileIcon,
  FolderIcon, ImageIcon, LinkIcon, MonitorIcon, PinIcon, PlayIcon, SearchIcon, SmartphoneIcon, TrashIcon,
} from "./Icons";

type FilterMode = "all" | "pinned" | "media";
type RenderEntry =
  | { type: "item"; item: ClipItemDTO }
  | { type: "folded-pill"; runKey: string; deviceID: string; deviceName: string; hiddenCount: number; expanded: boolean };
interface ClipActions { onCopy: (id: string) => void; onTogglePin: (id: string) => void; onDelete: (id: string) => void; onReveal: (id: string) => void; onOpenURL: (url: string) => void; }
interface ClipListProps extends ClipActions { items: ClipItemDTO[]; devices: DeviceSummaryDTO[]; localDeviceId: string; copiedId: string | null; }

const REMOTE_RUN_VISIBLE = 3;
const KIND_LABELS: Partial<Record<ClipKind, string>> = { url: "链接", color: "颜色", image: "图片", video: "视频", file: "文件" };
const PHONE_RE = /(iphone|ipad|android|pixel|galaxy|xiaomi|redmi|huawei|mate|pura|oppo|vivo|oneplus|harmony|phone)/i;
const norm = (s: string) => s.trim().toLowerCase();

function formatItemTime(iso: string): string {
  const d = new Date(iso), now = new Date();
  if (Number.isNaN(d.getTime())) return "";
  return d.getFullYear() === now.getFullYear() && d.getMonth() === now.getMonth() && d.getDate() === now.getDate()
    ? d.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })
    : d.toLocaleDateString([], { month: "short", day: "numeric" });
}

const DeviceGlyph = ({ name, isLocal, size = 11 }: { name: string; isLocal: boolean; size?: number }) =>
  !isLocal && PHONE_RE.test(name) ? <SmartphoneIcon size={size} /> : <MonitorIcon size={size} />;

const ClipCard = memo(function ClipCard({ item, isLocal, isCopied, onCopy, onTogglePin, onDelete, onReveal, onOpenURL }: ClipActions & { item: ClipItemDTO; isLocal: boolean; isCopied: boolean }) {
  const tag = KIND_LABELS[item.kind];
  return (
    <div className={`clip-card ${isCopied ? "copied" : ""}`}>
      <button type="button" className="clip-main" onClick={() => onCopy(item.id)} title="点击复制到系统剪贴板">
        {(item.kind === "image" || item.kind === "video") && (
          <div className="media-thumb">
            {item.thumbnailDataUrl ? <img src={item.thumbnailDataUrl} alt={item.mediaFileName || "媒体预览"} /> : <ImageIcon size={16} />}
            {item.kind === "video" && <span className="video-badge-overlay"><PlayIcon size={16} /></span>}
          </div>
        )}
        {item.kind === "color" && <div className="color-swatch" style={{ backgroundColor: item.text || "#3B76F6" }} />}
        {item.kind === "url" && <div className="kind-glyph"><LinkIcon size={14} /></div>}
        {item.kind === "file" && <div className="kind-glyph file"><FileIcon size={14} /></div>}
        <div className="clip-body">
          <div className={`clip-preview ${item.kind === "color" ? "mono" : ""}`}>{item.displayPreview}</div>
          <div className="clip-meta">
            {tag && <span className="kind-tag">{tag}</span>}
            <span className={`device-badge ${isLocal ? "local" : "remote"}`} title={item.originDeviceName}>
              <DeviceGlyph name={item.originDeviceName} isLocal={isLocal} size={10} />
              <span>{isLocal ? "本机" : item.originDeviceName}</span>
            </span>
            <span>·</span><span>{formatItemTime(item.createdAt)}</span>
            {isCopied && <><span>·</span><span className="copied-hint"><CheckIcon size={11} /> 已复制</span></>}
          </div>
        </div>
      </button>
      <div className="clip-actions">
        {item.kind === "url" && item.text && <button type="button" className="clip-action-btn" onClick={() => onOpenURL(item.text!)} title="在浏览器中打开"><ExternalLinkIcon size={13} /></button>}
        {item.hasLocalMedia && <button type="button" className="clip-action-btn" onClick={() => onReveal(item.id)} title="在文件管理器中显示"><FolderIcon size={13} /></button>}
        <button type="button" className={`clip-action-btn ${item.isPinned ? "pinned" : ""}`} onClick={() => onTogglePin(item.id)} title={item.isPinned ? "取消收藏" : "置顶收藏"}><PinIcon size={13} filled={item.isPinned} /></button>
        <button type="button" className="clip-action-btn delete" onClick={() => onDelete(item.id)} title="删除记录"><TrashIcon size={13} /></button>
      </div>
    </div>
  );
});

export function ClipList({ items, devices, localDeviceId, copiedId, onCopy, onTogglePin, onDelete, onReveal, onOpenURL }: ClipListProps) {
  const [query, setQuery] = useState("");
  const [filter, setFilter] = useState<FilterMode>("all");
  const [selectedDevice, setSelectedDevice] = useState("all");
  const [expandedRuns, setExpandedRuns] = useState<Record<string, boolean>>({});
  const localKey = norm(localDeviceId);

  const deviceOptions = useMemo<DeviceSummaryDTO[]>(() => {
    let base = devices;
    if (!base.length) {
      const map = new Map<string, DeviceSummaryDTO>();
      for (const it of items) {
        const k = norm(it.originDeviceID);
        if (!k) continue;
        const cur = map.get(k);
        if (cur) { cur.itemCount += 1; if (it.createdAt > cur.lastSeenAt) { cur.lastSeenAt = it.createdAt; if (it.originDeviceName) cur.deviceName = it.originDeviceName; } }
        else map.set(k, { deviceID: it.originDeviceID, deviceName: it.originDeviceName || it.originDeviceID, itemCount: 1, lastSeenAt: it.createdAt, isLocal: k === localKey });
      }
      base = [...map.values()].sort((a, b) => b.lastSeenAt.localeCompare(a.lastSeenAt));
    }
    const isLocalDev = (d: DeviceSummaryDTO) => d.isLocal || norm(d.deviceID) === localKey;
    return [...base].sort((a, b) => Number(isLocalDev(b)) - Number(isLocalDev(a)));
  }, [devices, items, localKey]);

  const effectiveDevice = useMemo(() =>
    selectedDevice !== "all" && deviceOptions.some((d) => norm(d.deviceID) === norm(selectedDevice)) ? selectedDevice : "all",
  [selectedDevice, deviceOptions]);

  const filtered = useMemo(() => {
    const q = norm(query), dev = effectiveDevice === "all" ? "" : norm(effectiveDevice);
    return items.filter((it) =>
      (!dev || norm(it.originDeviceID) === dev) &&
      (filter !== "pinned" || it.isPinned) &&
      (filter !== "media" || it.kind === "image" || it.kind === "video" || it.kind === "file") &&
      (!q || [it.displayPreview, it.text, it.mediaFileName, it.originDeviceName].some((s) => s?.toLowerCase().includes(q))),
    );
  }, [items, query, filter, effectiveDevice]);

  const renderEntries = useMemo<RenderEntry[]>(() => {
    if (effectiveDevice !== "all" || filter !== "all" || query.trim()) return filtered.map((item) => ({ type: "item", item }));
    const entries: RenderEntry[] = [];
    for (let i = 0; i < filtered.length; ) {
      const cur = filtered[i], devKey = norm(cur.originDeviceID);
      if (cur.isPinned || !devKey || devKey === localKey) { entries.push({ type: "item", item: cur }); i += 1; continue; }
      let j = i + 1;
      while (j < filtered.length && !filtered[j].isPinned && norm(filtered[j].originDeviceID) === devKey) j += 1;
      const runKey = j - i > REMOTE_RUN_VISIBLE ? `${devKey}:${filtered[i + REMOTE_RUN_VISIBLE].id}` : "";
      const expanded = Boolean(runKey && expandedRuns[runKey]);
      const end = !runKey || expanded ? j : i + REMOTE_RUN_VISIBLE;
      for (let k = i; k < end; k += 1) entries.push({ type: "item", item: filtered[k] });
      if (runKey) entries.push({ type: "folded-pill", runKey, deviceID: cur.originDeviceID, deviceName: cur.originDeviceName || cur.originDeviceID, hiddenCount: j - i - REMOTE_RUN_VISIBLE, expanded });
      i = j;
    }
    return entries;
  }, [filtered, effectiveDevice, filter, query, localKey, expandedRuns]);

  return (
    <div className="main-content">
      <div className="toolbar">
        <div className="search-wrap">
          <span className="search-icon"><SearchIcon size={13} /></span>
          <input type="text" className="search-input" placeholder="搜索历史记录或来源设备…" value={query} onChange={(e) => setQuery(e.target.value)} />
        </div>
        <div className="filter-tabs" role="tablist" aria-label="筛选类型">
          {([["all", "全部"], ["pinned", "收藏"], ["media", "媒体"]] as const).map(([id, label]) => (
            <button key={id} type="button" role="tab" aria-selected={filter === id} className={`filter-tab ${filter === id ? "active" : ""}`} onClick={() => setFilter(id)}>{label}</button>
          ))}
        </div>
      </div>
      {deviceOptions.length > 0 && (
        <div className="device-filter-bar" role="tablist" aria-label="来源设备筛选">
          <button type="button" role="tab" aria-selected={effectiveDevice === "all"} className={`device-chip ${effectiveDevice === "all" ? "active" : ""}`} onClick={() => setSelectedDevice("all")}>
            <span>全部设备</span><span className="device-chip-count">{items.length}</span>
          </button>
          {deviceOptions.map((dev) => {
            const isLocal = dev.isLocal || norm(dev.deviceID) === localKey;
            const active = effectiveDevice !== "all" && norm(effectiveDevice) === norm(dev.deviceID);
            return (
              <button key={dev.deviceID} type="button" role="tab" aria-selected={active} className={`device-chip ${isLocal ? "local" : ""} ${active ? "active" : ""}`}
                onClick={() => setSelectedDevice(dev.deviceID)} title={isLocal ? `本机（${dev.deviceName}）` : dev.deviceName}>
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
          <div className="empty-icon"><ClipboardIcon size={19} /></div>
          <p>{items.length === 0 ? "暂无记录，复制文字、截图或在文件管理器复制图片/视频即可自动同步。" : "没有匹配的剪贴板记录。"}</p>
        </div>
      ) : (
        <div className="scroll-area"><div className="clip-list">
          {renderEntries.map((entry) => entry.type === "folded-pill" ? (
            <div key={entry.runKey} className="folded-run-pill">
              <button type="button" className="folded-run-toggle" onClick={() => setExpandedRuns((p) => ({ ...p, [entry.runKey]: !p[entry.runKey] }))}>
                {entry.expanded ? <ChevronUpIcon size={12} /> : <ChevronDownIcon size={12} />}
                <span>{entry.expanded ? `收起来自 ${entry.deviceName} 的 ${entry.hiddenCount} 条` : `来自 ${entry.deviceName} 的另外 ${entry.hiddenCount} 条 · 展开`}</span>
              </button>
              <button type="button" className="folded-run-filter" onClick={() => setSelectedDevice(entry.deviceID)} title={`仅显示来自 ${entry.deviceName} 的记录`}>仅看此设备</button>
            </div>
          ) : (
            <ClipCard key={entry.item.id} item={entry.item} isLocal={norm(entry.item.originDeviceID) === localKey} isCopied={copiedId === entry.item.id}
              onCopy={onCopy} onTogglePin={onTogglePin} onDelete={onDelete} onReveal={onReveal} onOpenURL={onOpenURL} />
          ))}
        </div></div>
      )}
    </div>
  );
}
