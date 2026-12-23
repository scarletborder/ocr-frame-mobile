package ai.ocrframe.vlocr;

import android.content.ClipData;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.graphics.Bitmap;
import android.graphics.Color;
import android.graphics.pdf.PdfRenderer;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.ParcelFileDescriptor;
import android.provider.OpenableColumns;

import androidx.annotation.NonNull;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.UUID;

import ai.ocrframe.vlocr.quicktranslate.QuickTranslateBridge;
import ai.ocrframe.vlocr.quicktranslate.QuickTranslateEngineHolder;
import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodChannel;

/**
 * Flutter host. The whole app (UI, model lifecycle, FFI) lives in Dart;
 * this class only supplies the platform glue:
 *   · 系统分享菜单入口（图片 / PDF）→ 把内容复制到缓存目录后交给 Dart 导入；
 *   · PDF 逐页渲染（android.graphics.pdf.PdfRenderer）→ 生成图片后复用扫描流程。
 */
public class MainActivity extends FlutterActivity {
    private static final String CHANNEL = "ai.ocrframe.vlocr/platform";
    private static final float PDF_MAX_DIMENSION = 2000f;

    private MethodChannel channel;
    private Map<String, Object> pendingShare;
    private boolean pendingQuickControl;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        QuickTranslateBridge.INSTANCE.attachActivity(this);
        if (savedInstanceState == null) {
            handleShareIntent(getIntent());
            if (handleQuickControlIntent(getIntent())) {
                pendingQuickControl = true;
            }
        }
    }

    @Override
    protected void onDestroy() {
        QuickTranslateBridge.INSTANCE.detachActivity(this);
        channel = null;
        super.onDestroy();
    }

    @Override
    @NonNull
    public FlutterEngine provideFlutterEngine(@NonNull Context context) {
        // 与悬浮球 / 磁贴触发共用同一个常驻 FlutterEngine，避免拉起第二个重型引擎。
        return QuickTranslateEngineHolder.INSTANCE.getOrCreate(context);
    }

    @Override
    public boolean shouldDestroyEngineWithHost() {
        return false;
    }

    @Override
    public void configureFlutterEngine(@NonNull FlutterEngine flutterEngine) {
        // 引擎由 QuickTranslateEngineHolder 创建时已经注册插件并启动 Dart 入口，这里不再调用
        // super.configureFlutterEngine（否则会重复注册插件）。
        channel = new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), CHANNEL);
        channel.setMethodCallHandler((call, result) -> {
            switch (call.method) {
                case "consumeShareIntent":
                    result.success(takePendingShare());
                    break;
                case "consumeQuickControlOpen": {
                    boolean pending = pendingQuickControl;
                    pendingQuickControl = false;
                    result.success(pending);
                    break;
                }
                case "renderPdf":
                    renderPdf(call.argument("path"), result);
                    break;
                case "openUrl":
                    openUrl(call.argument("url"), result);
                    break;
                default:
                    result.notImplemented();
                    break;
            }
        });
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        if (handleShareIntent(intent) && channel != null) {
            channel.invokeMethod("onShareIntent", null);
        }
        if (handleQuickControlIntent(intent)) {
            pendingQuickControl = true;
            if (channel != null) {
                pendingQuickControl = false;
                channel.invokeMethod("onQuickControlOpen", null);
            }
        }
    }

    private boolean handleQuickControlIntent(Intent intent) {
        if (intent == null) return false;
        boolean open = intent.getBooleanExtra("quick_control_open", false);
        if (open) {
            intent.removeExtra("quick_control_open");
        }
        return open;
    }

    // ------------------------------------------------------------------
    // 分享 Intent
    // ------------------------------------------------------------------

    private synchronized Map<String, Object> takePendingShare() {
        Map<String, Object> value = pendingShare;
        pendingShare = null;
        return value;
    }

    private synchronized void setPendingShare(Map<String, Object> value) {
        pendingShare = value;
    }

    private boolean handleShareIntent(Intent intent) {
        if (intent == null) return false;
        String action = intent.getAction();
        if (!Intent.ACTION_SEND.equals(action) && !Intent.ACTION_SEND_MULTIPLE.equals(action)) {
            return false;
        }
        ArrayList<Uri> uris = collectStreams(intent);
        if (uris.isEmpty()) return false;

        String intentType = intent.getType();
        File root = new File(getCacheDir(), "share_import/" + UUID.randomUUID());
        if (!root.exists() && !root.mkdirs()) return false;

        List<Map<String, Object>> files = new ArrayList<>();
        int savedIndex = 0;
        for (int i = 0; i < uris.size(); i++) {
            Uri uri = uris.get(i);
            String displayName = queryDisplayName(uri, i);
            String mime = resolveMime(uri, intentType, displayName);
            if (!isSupported(mime, displayName)) continue;
            try {
                String extension = extensionFor(displayName, mime);
                File target = new File(root, savedIndex + extension);
                copyUriToFile(uri, target);
                Map<String, Object> item = new HashMap<>();
                item.put("path", target.getAbsolutePath());
                item.put("name", displayName);
                item.put("mime", mime);
                files.add(item);
                savedIndex++;
            } catch (Exception error) {
                // 单个文件复制失败不影响同批其它文件；全失败时下面统一返回 false。
            }
        }
        if (files.isEmpty()) return false;

        Map<String, Object> payload = new HashMap<>();
        payload.put("sourceApp", resolveSourceApp(intent));
        payload.put("files", files);
        setPendingShare(payload);
        return true;
    }

    private ArrayList<Uri> collectStreams(Intent intent) {
        ArrayList<Uri> uris = new ArrayList<>();
        ClipData clip = intent.getClipData();
        if (clip != null) {
            for (int i = 0; i < clip.getItemCount(); i++) {
                Uri uri = clip.getItemAt(i).getUri();
                if (uri != null) uris.add(uri);
            }
        }
        if (uris.isEmpty()) {
            try {
                if (Build.VERSION.SDK_INT >= 33) {
                    ArrayList<Uri> extra = intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri.class);
                    if (extra != null) uris.addAll(extra);
                    if (uris.isEmpty()) {
                        Uri single = intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri.class);
                        if (single != null) uris.add(single);
                    }
                } else {
                    //noinspection deprecation
                    ArrayList<Uri> extra = intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM);
                    if (extra != null) uris.addAll(extra);
                    if (uris.isEmpty()) {
                        //noinspection deprecation
                        Uri single = intent.getParcelableExtra(Intent.EXTRA_STREAM);
                        if (single != null) uris.add(single);
                    }
                }
            } catch (Exception ignored) {
                // EXTRA_STREAM 形态异常时继续尝试 data。
            }
        }
        if (uris.isEmpty()) {
            Uri data = intent.getData();
            if (data != null) uris.add(data);
        }
        return uris;
    }

    private String queryDisplayName(Uri uri, int index) {
        ContentResolver resolver = getContentResolver();
        try (Cursor cursor = resolver.query(uri, new String[]{OpenableColumns.DISPLAY_NAME},
                null, null, null)) {
            if (cursor != null && cursor.moveToFirst()) {
                int column = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME);
                if (column >= 0) {
                    String name = cursor.getString(column);
                    if (name != null && !name.trim().isEmpty()) {
                        return sanitizeFileName(name);
                    }
                }
            }
        } catch (Exception ignored) {
            // 某些 content URI 不支持 query，退回路径末段。
        }
        String last = uri.getLastPathSegment();
        if (last != null && !last.trim().isEmpty()) return sanitizeFileName(last);
        return "shared-" + (index + 1);
    }

    private String resolveMime(Uri uri, String intentType, String displayName) {
        try {
            String type = getContentResolver().getType(uri);
            if (type != null && !type.isEmpty()) return type;
        } catch (Exception ignored) {
            // ignore
        }
        if (intentType != null && !intentType.isEmpty() && !intentType.contains("*")) {
            return intentType;
        }
        String lower = displayName.toLowerCase(Locale.ROOT);
        if (lower.endsWith(".pdf")) return "application/pdf";
        if (lower.endsWith(".png")) return "image/png";
        if (lower.endsWith(".webp")) return "image/webp";
        if (lower.endsWith(".heic") || lower.endsWith(".heif")) return "image/heic";
        if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
        return intentType != null ? intentType : "";
    }

    private boolean isSupported(String mime, String displayName) {
        if (mime != null) {
            String lower = mime.toLowerCase(Locale.ROOT);
            if (lower.startsWith("image/")) return true;
            if (lower.equals("application/pdf")) return true;
        }
        String lower = displayName.toLowerCase(Locale.ROOT);
        return lower.endsWith(".pdf") || lower.endsWith(".jpg") || lower.endsWith(".jpeg")
                || lower.endsWith(".png") || lower.endsWith(".webp")
                || lower.endsWith(".heic") || lower.endsWith(".heif");
    }

    private String sanitizeFileName(String name) {
        String cleaned = name.replace('/', '_').replace('\\', '_').replace(':', '_').trim();
        return cleaned.isEmpty() ? "shared" : cleaned;
    }

    private String extensionFor(String name, String mime) {
        int dot = name.lastIndexOf('.');
        if (dot > 0 && dot < name.length() - 1) {
            String ext = name.substring(dot);
            if (ext.matches("\\.[A-Za-z0-9]{1,8}")) return ext.toLowerCase(Locale.ROOT);
        }
        String lower = mime == null ? "" : mime.toLowerCase(Locale.ROOT);
        if (lower.equals("application/pdf")) return ".pdf";
        if (lower.startsWith("image/")) {
            String sub = lower.substring("image/".length());
            int plus = sub.indexOf('+');
            if (plus >= 0) sub = sub.substring(0, plus);
            if (sub.equals("jpeg")) return ".jpg";
            if (sub.matches("[a-z0-9]+")) return "." + sub;
        }
        return ".bin";
    }

    private void copyUriToFile(Uri uri, File target) throws IOException {
        InputStream input = null;
        try {
            input = getContentResolver().openInputStream(uri);
            if (input == null && "file".equals(uri.getScheme()) && uri.getPath() != null) {
                input = new FileInputStream(uri.getPath());
            }
            if (input == null) throw new IOException("无法读取分享内容。");
            try (FileOutputStream output = new FileOutputStream(target)) {
                byte[] buffer = new byte[64 * 1024];
                int read;
                while ((read = input.read(buffer)) != -1) {
                    output.write(buffer, 0, read);
                }
            }
        } finally {
            if (input != null) {
                try {
                    input.close();
                } catch (IOException ignored) {
                    // ignore
                }
            }
        }
    }

    private String resolveSourceApp(Intent intent) {
        String packageName = null;
        try {
            Uri referrer = intent.getParcelableExtra(Intent.EXTRA_REFERRER);
            if (referrer != null && "android-app".equals(referrer.getScheme())) {
                packageName = referrer.getHost();
            }
        } catch (Exception ignored) {
            // ignore
        }
        if (packageName == null) {
            try {
                String referrerName = intent.getStringExtra("android.intent.extra.REFERRER_NAME");
                if (referrerName != null && referrerName.startsWith("android-app://")) {
                    packageName = Uri.parse(referrerName).getHost();
                }
            } catch (Exception ignored) {
                // ignore
            }
        }
        if (packageName == null) {
            try {
                packageName = getCallingPackage();
            } catch (Exception ignored) {
                // ignore
            }
        }
        if (packageName == null || packageName.equals(getPackageName())) return "系统";
        try {
            PackageManager manager = getPackageManager();
            ApplicationInfo info = manager.getApplicationInfo(packageName, 0);
            CharSequence label = manager.getApplicationLabel(info);
            if (label != null && label.length() > 0) return label.toString();
        } catch (Exception ignored) {
            // 包不可见或已卸载：回落到系统。
        }
        return "系统";
    }

    // ------------------------------------------------------------------
    // 外部链接
    // ------------------------------------------------------------------

    private void openUrl(String url, MethodChannel.Result result) {
        if (url == null || url.isEmpty()) {
            result.error("INVALID_ARGUMENT", "缺少链接地址。", null);
            return;
        }
        try {
            Intent intent = new Intent(Intent.ACTION_VIEW, Uri.parse(url));
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            startActivity(intent);
            result.success(true);
        } catch (Exception error) {
            result.error("OPEN_URL_FAILED", "无法打开浏览器。", null);
        }
    }

    // ------------------------------------------------------------------
    // PDF 渲染
    // ------------------------------------------------------------------

    private void renderPdf(String path, MethodChannel.Result result) {
        if (path == null || path.isEmpty()) {
            result.error("INVALID_ARGUMENT", "缺少 PDF 路径。", null);
            return;
        }
        new Thread(() -> {
            try {
                List<String> pages = renderPdfPages(new File(path));
                runOnUiThread(() -> result.success(pages));
            } catch (Exception error) {
                String message = error.getMessage() != null ? error.getMessage() : "无法读取 PDF 文件。";
                runOnUiThread(() -> result.error("PDF_RENDER_FAILED", message, null));
            }
        }).start();
    }

    private List<String> renderPdfPages(File source) throws IOException {
        if (!source.exists()) throw new IOException("PDF 文件不存在。");
        File outputDirectory = new File(getCacheDir(), "pdf_pages/" + UUID.randomUUID());
        if (!outputDirectory.exists() && !outputDirectory.mkdirs()) {
            throw new IOException("无法创建 PDF 页面缓存目录。");
        }
        List<String> pages = new ArrayList<>();
        ParcelFileDescriptor descriptor = null;
        PdfRenderer renderer = null;
        try {
            descriptor = ParcelFileDescriptor.open(source, ParcelFileDescriptor.MODE_READ_ONLY);
            renderer = new PdfRenderer(descriptor);
            int count = renderer.getPageCount();
            if (count <= 0) throw new IOException("PDF 中没有可读取的页面。");
            for (int index = 0; index < count; index++) {
                PdfRenderer.Page page = renderer.openPage(index);
                try {
                    int width = page.getWidth();
                    int height = page.getHeight();
                    if (width <= 0 || height <= 0) continue;
                    float scale = Math.min(PDF_MAX_DIMENSION / Math.max(width, height), 3.0f);
                    int targetWidth = Math.max(1, Math.round(width * scale));
                    int targetHeight = Math.max(1, Math.round(height * scale));
                    Bitmap bitmap = Bitmap.createBitmap(targetWidth, targetHeight, Bitmap.Config.ARGB_8888);
                    bitmap.eraseColor(Color.WHITE);
                    page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY);
                    File target = new File(outputDirectory,
                            String.format(Locale.ROOT, "page-%04d.jpg", index + 1));
                    try (FileOutputStream output = new FileOutputStream(target)) {
                        bitmap.compress(Bitmap.CompressFormat.JPEG, 92, output);
                    }
                    bitmap.recycle();
                    pages.add(target.getAbsolutePath());
                } finally {
                    page.close();
                }
            }
        } finally {
            if (renderer != null) renderer.close();
            if (descriptor != null) {
                try {
                    descriptor.close();
                } catch (IOException ignored) {
                    // ignore
                }
            }
        }
        if (pages.isEmpty()) throw new IOException("PDF 中没有可读取的页面。");
        return pages;
    }
}
