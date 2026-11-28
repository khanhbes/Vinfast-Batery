import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { toast } from 'sonner';
import { FlaskConical, Loader2, RefreshCw, RotateCcw, ScanLine, Upload, Zap } from 'lucide-react';
import { scanModelActivate, scanModelPredict, scanModelRollback, scanModelUpload, scanModelsList } from '@/api';
import { PortalHttpError } from '@/lib/httpClient';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { StatusBadge } from '@/components/common/StatusBadge';

/** Bộ đọc đồng hồ xe (YOLO26-s của chủ app): các phiên bản, thử ảnh, kích hoạt. */
interface Rates { right: number; missing: number; wrong: number; n: number }
interface BenchKind { passed: boolean; total?: Record<string, Rates>; n?: number }
interface ScanModel {
  version: string;
  status: 'candidate' | 'active' | 'retired';
  imgsz?: number;
  input?: 'gray' | 'rgb';
  files?: Record<string, { sha256: string; bytes: number }>;
  bench?: Record<string, BenchKind>;
  note?: string;
  uploadedAt?: string;
  uploadedBy?: string;
  activatedAt?: string;
  source?: { val?: Record<string, number>; trainedAt?: string; epochs?: number };
}
/** Real scans of a version (counters from phones, no image, no reading). */
interface Usage {
  scans: number;
  lockedShare: number | null;
  lockMsAvg: number | null;
  msPerFrame: number | null;
  detectorShare: number | null;
  trackedShare: number | null;
  aiShare: number | null;
  socFixedShare: number | null;
  odoFixedShare: number | null;
  labels: { soc: number; odo: number };
}
interface Det { label: string; conf: number; box: [number, number, number, number] }
interface Prediction {
  soc: number | null; odoKm: number | null; tripKm: number | null; tempC: number | null;
  mode: string | null; confidence: number; boxes: Det[]; imageSize: [number, number]; model: string;
}

const FIELD_NAMES: Record<string, string> = { soc: '% pin', odo: 'ODO', temp: 'Nhiệt độ' };

function colorOf(label: string): string {
  if (label === 'screen') return '#9DB8E8';
  if (label.startsWith('f_')) return '#E8C170';
  if (/^d\d$/.test(label)) return '#34D399';
  if (label.startsWith('lbl_') || label.startsWith('ind_')) return '#F27FE0';
  return '#9A9EA5';
}

function pct(v?: number | null) {
  return v === undefined || v === null ? '—' : `${(v * 100).toFixed(1)}%`;
}

function seconds(ms?: number | null) {
  return ms === undefined || ms === null ? '—' : `${(ms / 1000).toFixed(1)} s`;
}

function mb(bytes?: number) {
  return bytes ? `${(bytes / 1024 / 1024).toFixed(1)} MB` : '—';
}

function errorText(error: unknown) {
  if (error instanceof PortalHttpError) {
    const user = (error.data as { userMessage?: string })?.userMessage;
    return user || error.message;
  }
  return 'Không thực hiện được. Thử lại sau.';
}

export default function ScanModels() {
  const [versions, setVersions] = useState<ScanModel[]>([]);
  const [state, setState] = useState<{ active?: string; previous?: string }>({});
  const [usage, setUsage] = useState<Record<string, Usage>>({});
  const [loading, setLoading] = useState(true);
  const [busy, setBusy] = useState<string | null>(null);

  const load = useCallback(async () => {
    setLoading(true);
    try {
      const body = await scanModelsList();
      setVersions(body.data.versions ?? []);
      setState(body.data.state ?? {});
      setUsage(body.data.stats ?? {});
    } catch (error) {
      toast.error(errorText(error));
    } finally {
      setLoading(false);
    }
  }, []);
  useEffect(() => { void load(); }, [load]);

  // ── upload ──
  const folderRef = useRef<HTMLInputElement>(null);
  const [picked, setPicked] = useState<{ manifest?: File; onnx?: File; tflite?: File }>({});
  const pickFiles = (list: FileList | null) => {
    const next: typeof picked = {};
    Array.from(list ?? []).forEach(file => {
      const name = file.name.toLowerCase();
      if (name === 'manifest.json') next.manifest = file;
      else if (name.endsWith('.onnx')) next.onnx = file;
      else if (name.endsWith('.tflite')) next.tflite = file;
    });
    setPicked(next);
  };
  const upload = async () => {
    if (!picked.manifest || !picked.onnx || !picked.tflite) {
      toast.error('Cần đủ manifest.json, model.onnx và model.tflite.');
      return;
    }
    setBusy('upload');
    try {
      const body = await scanModelUpload(await picked.manifest.text(), picked.onnx, picked.tflite);
      toast.success(`Đã tải lên ${body.data.version}. Thử ảnh rồi bấm Kích hoạt.`);
      setPicked({});
      if (folderRef.current) folderRef.current.value = '';
      await load();
      setTryVersion(body.data.version);
    } catch (error) {
      toast.error(errorText(error));
    } finally {
      setBusy(null);
    }
  };

  const activate = async (version: string) => {
    if (!window.confirm(`Kích hoạt ${version}? Máy chủ đổi bộ đọc trong 1 phút, điện thoại tải bản này ở lần kiểm tiếp theo.`)) return;
    setBusy(version);
    try {
      await scanModelActivate(version);
      toast.success(`${version} đang được dùng.`);
      await load();
    } catch (error) {
      toast.error(errorText(error));
    } finally {
      setBusy(null);
    }
  };
  const rollback = async () => {
    if (!state.previous || !window.confirm(`Quay lại ${state.previous}?`)) return;
    setBusy('rollback');
    try {
      await scanModelRollback();
      toast.success(`Đã quay lại ${state.previous}.`);
      await load();
    } catch (error) {
      toast.error(errorText(error));
    } finally {
      setBusy(null);
    }
  };

  // ── try a photo ──
  const [tryVersion, setTryVersion] = useState('');
  useEffect(() => {
    if (!tryVersion && versions.length) setTryVersion(state.active ?? versions[0].version);
  }, [versions, state.active, tryVersion]);
  const [image, setImage] = useState<{ file: File; url: string } | null>(null);
  const [lastOdo, setLastOdo] = useState('');
  const [prediction, setPrediction] = useState<Prediction | null>(null);
  const [minConf, setMinConf] = useState(0.25);
  const canvasRef = useRef<HTMLCanvasElement>(null);

  const predict = async () => {
    if (!image || !tryVersion) return;
    setBusy('predict');
    setPrediction(null);
    try {
      const body = await scanModelPredict(tryVersion, image.file, lastOdo);
      setPrediction(body.data);
    } catch (error) {
      toast.error(errorText(error));
    } finally {
      setBusy(null);
    }
  };

  useEffect(() => {
    const canvas = canvasRef.current;
    if (!canvas || !image) return;
    const img = new Image();
    img.onload = () => {
      const maxW = Math.min(900, canvas.parentElement?.clientWidth ?? 900);
      const k = Math.min(1, maxW / img.width);
      canvas.width = Math.round(img.width * k);
      canvas.height = Math.round(img.height * k);
      const ctx = canvas.getContext('2d');
      if (!ctx) return;
      ctx.drawImage(img, 0, 0, canvas.width, canvas.height);
      if (!prediction) return;
      ctx.lineWidth = 2;
      ctx.font = '12px ui-sans-serif, system-ui';
      prediction.boxes.filter(b => b.conf >= minConf).forEach(b => {
        const [x0, y0, x1, y1] = b.box.map(v => v * k);
        const color = colorOf(b.label);
        ctx.strokeStyle = color;
        ctx.strokeRect(x0, y0, x1 - x0, y1 - y0);
        const tag = `${b.label} ${b.conf.toFixed(2)}`;
        const w = ctx.measureText(tag).width + 6;
        ctx.fillStyle = color;
        ctx.fillRect(x0, Math.max(0, y0 - 15), w, 15);
        ctx.fillStyle = '#050506';
        ctx.fillText(tag, x0 + 3, Math.max(11, y0 - 3));
      });
    };
    img.src = image.url;
  }, [image, prediction, minConf]);

  const active = useMemo(() => versions.find(v => v.version === state.active), [versions, state.active]);

  return (
    <div className="space-y-6">
      <div>
        <h1 className="text-2xl font-semibold tracking-tight">Mô hình quét đồng hồ</h1>
        <p className="text-sm text-muted-foreground mt-1">
          Bộ đọc YOLO cho máy quét: điện thoại chạy TFLite, máy chủ chạy ONNX. Bản kích hoạt được máy chủ dùng ngay
          và điện thoại tự tải (Wi-Fi, một lần mỗi ngày, hoặc khi mở máy quét). Chỉ bản đạt bài đo (sai ≤ 1%, đúng ≥ 95%)
          mới kích hoạt được.
        </p>
      </div>

      <Card>
        <CardHeader className="flex flex-row items-start justify-between gap-4">
          <div>
            <CardTitle className="flex items-center gap-2"><Zap className="h-4 w-4" /> Đang dùng</CardTitle>
            <CardDescription>
              {active ? `${active.version} · kích hoạt ${active.activatedAt?.slice(0, 16).replace('T', ' ') ?? ''}` : 'Chưa có bản nào: máy quét dùng bộ đọc 7 đoạn và AI ảnh như cũ.'}
            </CardDescription>
          </div>
          <div className="flex gap-2">
            <Button variant="outline" size="sm" onClick={() => void load()} disabled={loading}>
              <RefreshCw className="h-4 w-4 mr-1" /> Tải lại
            </Button>
            <Button variant="outline" size="sm" onClick={() => void rollback()} disabled={!state.previous || busy !== null}>
              <RotateCcw className="h-4 w-4 mr-1" /> Quay lại bản trước
            </Button>
          </div>
        </CardHeader>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle className="flex items-center gap-2"><Upload className="h-4 w-4" /> Tải lên bản mới</CardTitle>
          <CardDescription>
            Chạy <code>.\tools\publish_dashboard_model.ps1 đường\dẫn\model.pt</code> trên laptop, rồi chọn cả 3 file trong
            thư mục <code>web\models\dashboard_detector\dist\&lt;phiên bản&gt;</code>.
          </CardDescription>
        </CardHeader>
        <CardContent className="space-y-3">
          <input ref={folderRef} type="file" multiple accept=".json,.onnx,.tflite"
                 onChange={e => pickFiles(e.target.files)} className="block text-sm" aria-label="Chọn file mô hình" />
          <div className="text-sm text-muted-foreground">
            manifest.json {picked.manifest ? '✓' : '—'} · model.onnx {picked.onnx ? `✓ ${mb(picked.onnx.size)}` : '—'} ·
            model.tflite {picked.tflite ? `✓ ${mb(picked.tflite.size)}` : '—'}
          </div>
          <Button onClick={() => void upload()} disabled={busy !== null || !picked.manifest || !picked.onnx || !picked.tflite}>
            {busy === 'upload' ? <Loader2 className="h-4 w-4 mr-1 animate-spin" /> : <Upload className="h-4 w-4 mr-1" />}
            Tải lên làm bản ứng viên
          </Button>
        </CardContent>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle className="flex items-center gap-2"><ScanLine className="h-4 w-4" /> Các phiên bản</CardTitle>
        </CardHeader>
        <CardContent className="overflow-x-auto">
          {loading ? <Loader2 className="h-5 w-5 animate-spin" /> : versions.length === 0 ? (
            <p className="text-sm text-muted-foreground">Chưa có phiên bản nào.</p>
          ) : (
            <table className="w-full text-sm">
              <thead className="text-left text-muted-foreground">
                <tr>
                  <th className="py-2 pr-3">Phiên bản</th><th className="pr-3">Trạng thái</th>
                  <th className="pr-3">Bài đo (TFLite)</th><th className="pr-3">Quét thật</th>
                  <th className="pr-3">Dung lượng</th>
                  <th className="pr-3">Ghi chú</th><th />
                </tr>
              </thead>
              <tbody>
                {versions.map(v => {
                  const bench = v.bench?.tflite;
                  const passed = v.bench?.onnx?.passed && v.bench?.tflite?.passed;
                  return (
                    <tr key={v.version} className="border-t border-border/50 align-top">
                      <td className="py-2 pr-3 font-mono">{v.version}<div className="text-xs text-muted-foreground">{v.uploadedAt?.slice(0, 16).replace('T', ' ')}</div></td>
                      <td className="pr-3">
                        <StatusBadge tone={v.status === 'active' ? 'success' : v.status === 'candidate' ? 'info' : 'neutral'} label={v.status === 'active' ? 'Đang dùng' : v.status === 'candidate' ? 'Ứng viên' : 'Đã thay'} />
                      </td>
                      <td className="pr-3">
                        <StatusBadge tone={passed ? 'success' : 'danger'} label={passed ? 'Đạt' : 'Chưa đạt'} />
                        {bench?.total && (
                          <div className="text-xs text-muted-foreground mt-1">
                            {Object.entries(bench.total).map(([k, r]) => (
                              <div key={k}>{FIELD_NAMES[k] ?? k}: đúng {pct(r.right)}, sai {pct(r.wrong)}</div>
                            ))}
                          </div>
                        )}
                      </td>
                      <td className="pr-3 text-xs text-muted-foreground">
                        {usage[v.version]?.scans ? (() => {
                          const u = usage[v.version];
                          return (
                            <>
                              <div className="text-foreground">{u.scans} lần quét · chốt {pct(u.lockedShare)}</div>
                              <div>Chốt sau {seconds(u.lockMsAvg)} · {u.msPerFrame ?? '—'} ms/khung</div>
                              <div>YOLO đọc {pct(u.detectorShare)} khung · bám kính {pct(u.trackedShare)}</div>
                              <div>Gửi máy chủ {pct(u.aiShare)}</div>
                              <div>Người dùng sửa: % {pct(u.socFixedShare)} ({u.labels.soc}) · ODO {pct(u.odoFixedShare)} ({u.labels.odo})</div>
                            </>
                          );
                        })() : 'Chưa có'}
                      </td>
                      <td className="pr-3 text-xs">TFLite {mb(v.files?.tflite?.bytes)}<br />ONNX {mb(v.files?.onnx?.bytes)}<br />Ảnh vào {v.input === 'rgb' ? 'màu' : 'xám'}</td>
                      <td className="pr-3 text-xs max-w-[220px]">{v.note || '—'}</td>
                      <td className="py-2">
                        <div className="flex gap-2 justify-end">
                          <Button size="sm" variant="outline" onClick={() => setTryVersion(v.version)}>
                            <FlaskConical className="h-4 w-4 mr-1" /> Thử
                          </Button>
                          {v.status !== 'active' && (
                            <Button size="sm" onClick={() => void activate(v.version)} disabled={!passed || busy !== null}>
                              {busy === v.version ? <Loader2 className="h-4 w-4 animate-spin" /> : 'Kích hoạt'}
                            </Button>
                          )}
                        </div>
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          )}
        </CardContent>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle className="flex items-center gap-2"><FlaskConical className="h-4 w-4" /> Thử ảnh đồng hồ</CardTitle>
          <CardDescription>Ảnh chỉ dùng để đọc lần này, máy chủ không lưu. Phiên bản: <span className="font-mono">{tryVersion || '—'}</span></CardDescription>
        </CardHeader>
        <CardContent className="space-y-3">
          <div className="flex flex-wrap items-center gap-3">
            <input type="file" accept="image/png,image/jpeg" aria-label="Chọn ảnh đồng hồ"
                   onChange={e => {
                     const file = e.target.files?.[0];
                     if (image) URL.revokeObjectURL(image.url);
                     setPrediction(null);
                     setImage(file ? { file, url: URL.createObjectURL(file) } : null);
                   }} className="text-sm" />
            <Input className="w-40" placeholder="ODO cũ (tùy chọn)" value={lastOdo} inputMode="numeric"
                   onChange={e => setLastOdo(e.target.value.replace(/[^\d]/g, ''))} />
            <Button onClick={() => void predict()} disabled={!image || !tryVersion || busy !== null}>
              {busy === 'predict' ? <Loader2 className="h-4 w-4 mr-1 animate-spin" /> : <ScanLine className="h-4 w-4 mr-1" />}
              Đọc
            </Button>
            <label className="text-sm flex items-center gap-2">
              Ngưỡng hiển thị {minConf.toFixed(2)}
              <input type="range" min={0.25} max={0.95} step={0.05} value={minConf}
                     onChange={e => setMinConf(Number(e.target.value))} aria-label="Ngưỡng độ tin" />
            </label>
          </div>
          {prediction && (
            <div className="grid grid-cols-2 sm:grid-cols-5 gap-3 text-sm">
              <div><div className="text-muted-foreground">% pin</div><div className="text-lg font-semibold">{prediction.soc ?? '—'}</div></div>
              <div><div className="text-muted-foreground">{prediction.mode === 'trip' ? 'TRIP' : 'ODO'}</div><div className="text-lg font-semibold">{(prediction.mode === 'trip' ? prediction.tripKm : prediction.odoKm) ?? '—'}</div></div>
              <div><div className="text-muted-foreground">Nhiệt độ</div><div className="text-lg font-semibold">{prediction.tempC ?? '—'}</div></div>
              <div><div className="text-muted-foreground">Độ tin</div><div className="text-lg font-semibold">{prediction.confidence.toFixed(2)}</div></div>
              <div><div className="text-muted-foreground">Số box</div><div className="text-lg font-semibold">{prediction.boxes.length}</div></div>
            </div>
          )}
          <div className="w-full"><canvas ref={canvasRef} className="max-w-full rounded-md" /></div>
        </CardContent>
      </Card>
    </div>
  );
}
