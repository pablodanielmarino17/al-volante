#!/usr/bin/env bash
# Genera el proyecto Android "Al volante" en ./proj
set -e
rm -rf proj
mkdir -p proj
cat > 'proj/build.gradle.kts' <<'EOF_ALVOLANTE'
plugins {
    id("com.android.application") version "8.5.2" apply false
    id("org.jetbrains.kotlin.android") version "1.9.24" apply false
}
EOF_ALVOLANTE
cat > 'proj/gradle.properties' <<'EOF_ALVOLANTE'
org.gradle.jvmargs=-Xmx3g
android.useAndroidX=true
kotlin.code.style=official
EOF_ALVOLANTE
cat > 'proj/settings.gradle.kts' <<'EOF_ALVOLANTE'
pluginManagement { repositories { google(); mavenCentral(); gradlePluginPortal() } }
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories { google(); mavenCentral() }
}
rootProject.name = "AlVolante"
include(":app")
EOF_ALVOLANTE
mkdir -p "proj/app"
cat > 'proj/app/build.gradle.kts' <<'EOF_ALVOLANTE'
plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}
android {
    namespace = "com.pablo.alvolante"
    compileSdk = 34
    defaultConfig {
        applicationId = "com.pablo.alvolante"
        minSdk = 29
        targetSdk = 34
        versionCode = 9
        versionName = "3.0"
        ndk { abiFilters += listOf("arm64-v8a", "armeabi-v7a") }
    }
    signingConfigs {
        create("fija") {
            storeFile = file("../../keystore/debug.jks")
            storePassword = "android"
            keyAlias = "androiddebugkey"
            keyPassword = "android"
        }
    }
    buildTypes { getByName("debug") { signingConfig = signingConfigs.getByName("fija") } }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
}
dependencies {
    implementation("com.google.mlkit:text-recognition:16.0.1")
}
EOF_ALVOLANTE
mkdir -p "proj/app/src/main"
cat > 'proj/app/src/main/AndroidManifest.xml' <<'EOF_ALVOLANTE'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">
    <uses-permission android:name="android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS" />
    <uses-permission android:name="android.permission.INTERNET" />
    <application
        android:label="Al volante"
        android:icon="@drawable/ic_launcher"
        android:allowBackup="true"
        android:theme="@android:style/Theme.DeviceDefault.DayNight">
        <activity android:name=".MainActivity" android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>
        <service
            android:name=".DidiReaderService"
            android:exported="true"
            android:label="@string/a11y_label"
            android:permission="android.permission.BIND_ACCESSIBILITY_SERVICE">
            <intent-filter>
                <action android:name="android.accessibilityservice.AccessibilityService" />
            </intent-filter>
            <meta-data android:name="android.accessibilityservice" android:resource="@xml/accessibility_config" />
        </service>
    </application>
</manifest>
EOF_ALVOLANTE
mkdir -p "proj/app/src/main/java/com/pablo/alvolante"
cat > 'proj/app/src/main/java/com/pablo/alvolante/DidiReaderService.kt' <<'EOF_ALVOLANTE'
package com.pablo.alvolante

import android.accessibilityservice.AccessibilityService
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.Display
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.LinearLayout
import android.widget.TextView
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.latin.TextRecognizerOptions

/** Lee la pantalla de DiDi (solo lectura) y muestra el semáforo. Nunca toca ni acepta nada. */
class DidiReaderService : AccessibilityService() {
    companion object {
        @Volatile var instance: DidiReaderService? = null
        @Volatile var lastLines: List<String> = emptyList()
        val seenPkgs = LinkedHashSet<String>()
        // textos de DiDi que aparecen cuando ya tomaste el viaje
        val VIAJE = listOf("iniciar viaje", "finalizar viaje", "terminar viaje", "comenzar viaje", "llegué", "ya llegué",
            "pasajero a bordo", "ir a buscar", "recoger al pasajero", "en camino al punto", "deslizá para", "desliza para")
    }

    private val h = Handler(Looper.getMainLooper())
    private var overlay: Overlay? = null
    private var scheduled = false
    private var lastSeenReq = 0L
    private var currentSig: String? = null
    private var currentPedido: Pedido? = null
    private var currentRiesgo: Riesgo? = null
    // el último pedido mostrado, para saber si lo tomaste (sirve para aprender tus zonas)
    private var pendingTs = 0L
    private var pendingOrig: String? = null
    private var pendingDest: String? = null
    private var pendingVerde = false
    private val vistos = LinkedHashMap<String, Long>()
    private var lastOcr = 0L
    private var ocrBusy = false
    private var urgent = false
    private var lastDidiEvent = 0L

    private val scanR = Runnable { scheduled = false; scan() }
    private val tick = object : Runnable {
        override fun run() {
            if (currentSig != null) {
                if (System.currentTimeMillis() - lastSeenReq > 1200) scan()
                if (currentSig != null && System.currentTimeMillis() - lastSeenReq > 4500) {
                    overlay?.hide()
                    currentSig = null
                }
            }
            h.postDelayed(this, 800)
        }
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        overlay = Overlay(this)
        instance = this
        lastDidiEvent = System.currentTimeMillis()
        soloDidi()
        Zonas.cargar(this)
        Thread { Store.limpiarViejo(this) }.start()
        h.post(tick)
        h.postDelayed(autoApagado, 60000)
    }

    override fun onDestroy() {
        instance = null
        overlay?.hide()
        h.removeCallbacksAndMessages(null)
        super.onDestroy()
    }

    /** Seguridad: en cuanto conoce el paquete de DiDi, deja de recibir eventos de cualquier otra app (bancos incluidos). */
    private fun soloDidi() {
        val pk = Store.getS(this, "didi_pkg", "")
        if (pk.isEmpty()) return
        try {
            val si = serviceInfo ?: return
            si.packageNames = pk.split(",").filter { it.isNotBlank() }.toTypedArray()
            serviceInfo = si
        } catch (e: Exception) { }
    }

    private fun recordarDidi(pkg: String) {
        val actual = Store.getS(this, "didi_pkg", "")
        if (actual.split(",").contains(pkg)) return
        Store.setS(this, "didi_pkg", if (actual.isEmpty()) pkg else actual + "," + pkg)
        soloDidi()
    }

    /** Seguridad: si DiDi no aparece en pantalla por un rato, la lectura se apaga sola. */
    private val autoApagado = object : Runnable {
        override fun run() {
            val min = Store.getD(this@DidiReaderService, "auto_off", 60.0)
            if (min > 0 && System.currentTimeMillis() - lastDidiEvent > min * 60000) { apagar(); return }
            h.postDelayed(this, 60000)
        }
    }

    /** Apaga la lectura (la Accesibilidad de Al volante queda desactivada hasta que la vuelvas a prender). */
    fun apagar() {
        overlay?.hide()
        try { disableSelf() } catch (e: Exception) { }
    }

    override fun onInterrupt() {}

    private fun isDidi(p: String): Boolean {
        val l = p.lowercase()
        return l.contains("didi") || l.contains("xiaojukeji")
    }

    override fun onAccessibilityEvent(e: AccessibilityEvent?) {
        if (e == null) return
        val pkg = e.packageName?.toString() ?: return
        if (pkg == packageName) return
        synchronized(seenPkgs) { if (seenPkgs.size < 40) seenPkgs.add(pkg) }
        if (!isDidi(pkg)) return
        recordarDidi(pkg)
        lastDidiEvent = System.currentTimeMillis()
        // una ventana nueva de DiDi (por ejemplo, la tarjeta de un pedido) se lee enseguida
        if (e.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED || e.eventType == AccessibilityEvent.TYPE_WINDOWS_CHANGED) urgent = true
        if (!scheduled) {
            scheduled = true
            h.postDelayed(scanR, if (urgent) 150L else 300L)
        }
    }

    private fun collect(n: AccessibilityNodeInfo?, out: ArrayList<String>, depth: Int) {
        if (n == null || depth > 50 || out.size > 900) return
        val tx = n.text?.toString()
        if (tx != null) for (t in tx.split('\n')) { val s = t.trim(); if (s.isNotEmpty()) out.add(s) }
        val cd = n.contentDescription?.toString()
        if (cd != null && cd != tx) for (t in cd.split('\n')) { val s = t.trim(); if (s.isNotEmpty()) out.add(s) }
        for (i in 0 until n.childCount) collect(n.getChild(i), out, depth + 1)
    }

    fun scan() {
        val lines = ArrayList<String>()
        var visible = false
        try {
            for (w in windows) {
                val r = w.root ?: continue
                if (isDidi(r.packageName?.toString() ?: "")) { visible = true; collect(r, lines, 0) }
            }
        } catch (e: Exception) { }
        if (!visible) {
            try {
                val r = rootInActiveWindow
                if (r != null && isDidi(r.packageName?.toString() ?: "")) { visible = true; collect(r, lines, 0) }
            } catch (e: Exception) { }
        }
        if (!visible) return
        val now = System.currentTimeMillis()
        if (lines.isNotEmpty()) lastLines = lines
        if (Store.getB(this, "aprender", false)) Store.learnLines(this, lines)
        revisarEstado(lines, now)

        val p = Parser.parse(lines)
        if (p != null) { handlePedido(p, now); return }
        maybeOcr()
    }

    /** En viaje: detecta si tomaste el último pedido (sirve para aprender tus zonas). */
    private fun revisarEstado(lines: List<String>, now: Long) {
        val low = lines.joinToString(" ").lowercase()
        val enViaje = VIAJE.any { low.contains(it) }
        if (enViaje && pendingTs > 0 && now - pendingTs < 300000 && now - lastSeenReq > 1500) {
            val o = pendingOrig; val d = pendingDest; val v = pendingVerde
            pendingTs = 0
            Thread { Store.tomado(this, o, d, v) }.start()
        }
    }

    private fun handlePedido(p: Pedido, now: Long) {
        lastSeenReq = now
        val sig = p.price.toString() + "|" + p.tKm + "|" + p.pKm
        if (sig == currentSig) return
        currentSig = sig
        currentPedido = p
        currentRiesgo = Riesgo(true, null, null, false)
        val ev = Evaluator.eval(this, p, currentRiesgo)
        overlay?.show(ev)
        pendingTs = now
        pendingOrig = p.origin
        pendingDest = p.dest
        pendingVerde = ev.scoreBase >= 1.0
        // un pedido verde cuenta una sola vez para la zona de destino, aunque reaparezca
        vistos.entries.removeAll { now - it.value > 600000 }
        if (pendingVerde && !vistos.containsKey(sig)) {
            vistos[sig] = now
            val d = p.dest
            Thread { Store.verde(this, d) }.start()
        }
        Zonas.evaluar(this, p) { r ->
            if (currentSig == sig) {
                currentRiesgo = r
                overlay?.show(Evaluator.eval(this, p, r))
            }
        }
    }

    /** Si DiDi no deja leer la tarjeta como texto, saca una foto de la pantalla y la lee. */
    private fun maybeOcr() {
        if (Build.VERSION.SDK_INT < 30) return
        if (!Store.getB(this, "ocr", true)) return
        val now = System.currentTimeMillis()
        // al instante si DiDi abrió una ventana; si no, más espaciado para cuidar la batería
        val gap = if (urgent) 500L else if (currentSig != null || now - lastDidiEvent < 2000) 1500L else 3500L
        if (ocrBusy || now - lastOcr < gap) return
        urgent = false
        ocrBusy = true
        lastOcr = now
        try {
            takeScreenshot(Display.DEFAULT_DISPLAY, mainExecutor, object : AccessibilityService.TakeScreenshotCallback {
                override fun onSuccess(r: AccessibilityService.ScreenshotResult) {
                    var bmp: Bitmap? = null
                    try {
                        val hb = r.hardwareBuffer
                        bmp = Bitmap.wrapHardwareBuffer(hb, r.colorSpace)?.copy(Bitmap.Config.ARGB_8888, true)
                        hb.close()
                    } catch (e: Exception) { }
                    val b = bmp
                    if (b == null) { ocrBusy = false; return }
                    // se tapa la burbuja (para no leerse a sí misma) y se lee a resolución moderada para gastar menos
                    val rc = overlay?.rect()
                    if (rc != null) {
                        val pt = Paint()
                        pt.color = Color.WHITE
                        try { Canvas(b).drawRect(rc, pt) } catch (e: Exception) { }
                    }
                    var crop = b
                    if (crop.width > 1080) {
                        val k = 1080.0 / crop.width
                        crop = Bitmap.createScaledBitmap(crop, 1080, (crop.height * k).toInt(), true)
                    }
                    Ocr.readBitmap(crop) { txt ->
                        ocrBusy = false
                        if (txt != null) onOcrText(txt.split("\n"))
                    }
                }
                override fun onFailure(code: Int) { ocrBusy = false }
            })
        } catch (e: Exception) {
            ocrBusy = false
        }
    }

    private fun onOcrText(raw: List<String>) {
        val own = listOf(" /h", "comb. ≈", "Zona peligrosa", "no solés ir", "zona tuya", "zona conocida")
        val lines = raw.map { it.trim() }.filter { l -> l.isNotEmpty() && own.none { l.contains(it) } }
        val now = System.currentTimeMillis()
        revisarEstado(lines, now)
        val p = Parser.parse(lines)
        if (p != null) handlePedido(p, now)
    }

    fun test() {
        val p = Pedido(9900.0, "1,2", 3, 0.316, 29, 8.1, "Balvanera", "Puerto Madero",
            "Tucumán 3231, CABA - Balvanera", "Violeta Parra 1677, CABA - Puerto Madero")
        overlay?.show(Evaluator.eval(this, p, null))
        h.postDelayed({ if (currentSig == null) overlay?.hide() }, 8000)
    }
}

/** La burbuja: chica, sobre la mitad izquierda, para que la derecha (cancelar / rechazar de DiDi) quede libre. */
class Overlay(private val ctx: Context) {
    private val wm = ctx.getSystemService(Context.WINDOW_SERVICE) as WindowManager
    private var view: View? = null
    private val h = Handler(Looper.getMainLooper())
    private val hideR = Runnable { hide() }

    private fun dp(v: Double): Int = (v * ctx.resources.displayMetrics.density).toInt()

    /** Dónde está la burbuja en la pantalla (para taparla al leer con foto). */
    fun rect(): Rect? {
        val v = view ?: return null
        if (v.width == 0) return null
        val loc = IntArray(2)
        v.getLocationOnScreen(loc)
        return Rect(loc[0] - dp(4.0), loc[1] - dp(4.0), loc[0] + v.width + dp(4.0), loc[1] + v.height + dp(4.0))
    }

    fun show(e: Eval) {
        hide()
        val box = LinearLayout(ctx)
        box.orientation = LinearLayout.VERTICAL
        box.setPadding(dp(14.0), dp(10.0), dp(14.0), dp(12.0))
        val bg = GradientDrawable()
        bg.setColor(e.color)
        bg.cornerRadius = dp(18.0).toFloat()
        box.background = bg
        box.elevation = dp(8.0).toFloat()

        fun line(t: String, size: Float, bold: Boolean) {
            if (t.isEmpty()) return
            val tv = TextView(ctx)
            tv.text = t
            tv.textSize = size
            tv.setTextColor(e.textColor)
            tv.maxLines = 2
            if (bold) tv.typeface = Typeface.DEFAULT_BOLD
            box.addView(tv)
        }
        line(Fmt.miles(e.porHora) + " /h", 30f, true)
        line(e.label + " · " + e.min + " min", 17f, true)
        line(e.aviso, 13f, true)
        if (!e.comb.isNaN()) line("comb. ≈ " + Fmt.miles(e.comb), 12f, false)

        val w = (ctx.resources.displayMetrics.widthPixels * 0.5).toInt()
        val lp = WindowManager.LayoutParams(
            w,
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT
        )
        lp.gravity = Gravity.TOP or Gravity.START
        lp.x = dp(6.0)
        lp.y = dp(Store.getD(ctx, "overlay_y", 70.0))
        try { wm.addView(box, lp); view = box } catch (ex: Exception) { }
        h.removeCallbacks(hideR)
        h.postDelayed(hideR, 40000)
    }

    fun hide() {
        val v = view ?: return
        try { wm.removeView(v) } catch (ex: Exception) { }
        view = null
    }
}

object Ocr {
    private val client by lazy { TextRecognition.getClient(TextRecognizerOptions.DEFAULT_OPTIONS) }

    fun read(c: Context, uri: Uri, cb: (String?) -> Unit) {
        try {
            val img = InputImage.fromFilePath(c, uri)
            client.process(img)
                .addOnSuccessListener { cb(it.text) }
                .addOnFailureListener { cb(null) }
        } catch (e: Exception) {
            cb(null)
        }
    }

    fun readBitmap(b: Bitmap, cb: (String?) -> Unit) {
        try {
            client.process(InputImage.fromBitmap(b, 0))
                .addOnSuccessListener { cb(it.text) }
                .addOnFailureListener { cb(null) }
        } catch (e: Exception) {
            cb(null)
        }
    }
}
EOF_ALVOLANTE
mkdir -p "proj/app/src/main/java/com/pablo/alvolante"
cat > 'proj/app/src/main/java/com/pablo/alvolante/MainActivity.kt' <<'EOF_ALVOLANTE'
package com.pablo.alvolante

import android.app.Activity
import android.app.AlertDialog
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.text.Editable
import android.text.InputType
import android.text.TextWatcher
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.Switch
import android.widget.TextView
import android.widget.Toast

class MainActivity : Activity() {
    private lateinit var sv: ScrollView
    private lateinit var root: LinearLayout
    private var screen = "home"
    private var leyendoPlan = false

    private fun dp(v: Int): Int = (v * resources.displayMetrics.density).toInt()
    private fun toast(s: String) { Toast.makeText(this, s, Toast.LENGTH_LONG).show() }

    // colores (fondo, título, subtítulo)
    private val VERDE = intArrayOf(Color.rgb(0xEA, 0xF3, 0xDE), Color.rgb(0x27, 0x50, 0x0A), Color.rgb(0x3B, 0x6D, 0x11))
    private val AZUL = intArrayOf(Color.rgb(0xE6, 0xF1, 0xFB), Color.rgb(0x0C, 0x44, 0x7C), Color.rgb(0x18, 0x5F, 0xA5))
    private val AMBAR = intArrayOf(Color.rgb(0xFA, 0xEE, 0xDA), Color.rgb(0x63, 0x38, 0x06), Color.rgb(0x85, 0x4F, 0x0B))
    private val GRIS = intArrayOf(Color.rgb(0xF1, 0xEF, 0xE8), Color.rgb(0x44, 0x44, 0x41), Color.rgb(0x5F, 0x5E, 0x5A))
    private val VIOLETA = intArrayOf(Color.rgb(0xEE, 0xED, 0xFE), Color.rgb(0x3C, 0x34, 0x89), Color.rgb(0x53, 0x4A, 0xB7))
    private val NEUTRO = Color.argb(0x1A, 0x88, 0x87, 0x80)

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        screen = b?.getString("screen") ?: "home"
        sv = ScrollView(this)
        root = LinearLayout(this)
        root.orientation = LinearLayout.VERTICAL
        root.setPadding(dp(18), dp(20), dp(18), dp(48))
        sv.addView(root)
        setContentView(sv)
        Zonas.cargar(this)
        Thread { Store.limpiarViejo(this) }.start()
    }

    override fun onSaveInstanceState(o: Bundle) {
        super.onSaveInstanceState(o)
        o.putString("screen", screen)
    }

    override fun onResume() {
        super.onResume()
        show(screen)
        // cada vez que se abre la app, lee la planilla (si pasaron más de 2 minutos de la última lectura)
        if (System.currentTimeMillis() - Plan.leidoTs(this) > 120000) leerPlanilla(false)
    }

    private fun leerPlanilla(avisar: Boolean) {
        if (leyendoPlan) return
        if (Plan.url(this).isEmpty()) { if (avisar) toast("Primero pegá el link de la planilla en Configuración."); return }
        leyendoPlan = true
        Plan.actualizar(this) { ok, msg ->
            leyendoPlan = false
            if (avisar || !ok) toast(msg)
            if (!isFinishing) show(screen)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        if (screen != "home") show("home") else super.onBackPressed()
    }

    private fun show(s: String) {
        screen = s
        root.removeAllViews()
        when (s) {
            "vara" -> vara()
            "conf" -> conf()
            else -> home()
        }
        sv.scrollTo(0, 0)
    }

    // ---------- piezas ----------
    private fun round(c: Int, r: Int): GradientDrawable {
        val g = GradientDrawable()
        g.setColor(c)
        g.cornerRadius = dp(r).toFloat()
        return g
    }

    private fun tv(parent: LinearLayout, t: String, size: Float, bold: Boolean, color: Int? = null, top: Int = 4): TextView {
        val v = TextView(this)
        v.text = t
        v.textSize = size
        if (bold) v.setTypeface(v.typeface, Typeface.BOLD)
        if (color != null) v.setTextColor(color)
        v.setPadding(0, dp(top), 0, dp(2))
        parent.addView(v)
        return v
    }
    private fun h1(t: String) = tv(root, t, 28f, true, null, 0)
    private fun h2(t: String) = tv(root, t, 20f, true, null, 22)
    private fun p(t: String) = tv(root, t, 15f, false)
    private fun nota(t: String) = tv(root, t, 13f, false).also { it.alpha = 0.7f }

    private fun row(parent: LinearLayout = root): LinearLayout {
        val r = LinearLayout(this)
        r.orientation = LinearLayout.HORIZONTAL
        r.gravity = Gravity.CENTER_VERTICAL
        parent.addView(r)
        return r
    }

    private fun tile(parent: LinearLayout, icon: String, title: String, sub: String, c: IntArray, onClick: (() -> Unit)?) {
        val t = LinearLayout(this)
        t.orientation = LinearLayout.VERTICAL
        t.setPadding(dp(14), dp(14), dp(14), dp(14))
        t.background = round(c[0], 18)
        t.minimumHeight = dp(112)
        val lp = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        lp.setMargins(dp(5), dp(5), dp(5), dp(5))
        t.layoutParams = lp
        tv(t, icon, 26f, false, c[1], 0)
        tv(t, title, 17f, true, c[1], 6)
        tv(t, sub, 13f, false, c[2], 2)
        if (onClick != null) {
            t.isClickable = true
            t.setOnClickListener { onClick() }
        }
        parent.addView(t)
    }

    private fun metric(parent: LinearLayout, label: String, value: String) {
        val t = LinearLayout(this)
        t.orientation = LinearLayout.VERTICAL
        t.setPadding(dp(12), dp(10), dp(12), dp(10))
        t.background = round(NEUTRO, 12)
        val lp = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        lp.setMargins(dp(5), dp(5), dp(5), dp(5))
        t.layoutParams = lp
        tv(t, label, 13f, false, null, 0).alpha = 0.7f
        tv(t, value, 20f, true, null, 2)
        parent.addView(t)
    }

    private fun card(c: IntArray): LinearLayout {
        val box = LinearLayout(this)
        box.orientation = LinearLayout.VERTICAL
        box.setPadding(dp(16), dp(14), dp(16), dp(14))
        box.background = round(c[0], 16)
        val lp = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        lp.setMargins(0, dp(8), 0, dp(8))
        box.layoutParams = lp
        root.addView(box)
        return box
    }

    private fun btn(t: String, parent: LinearLayout = root, f: () -> Unit): Button {
        val b = Button(this)
        b.text = t
        b.isAllCaps = false
        b.textSize = 16f
        b.setOnClickListener { f() }
        parent.addView(b)
        return b
    }

    private fun back() {
        val b = TextView(this)
        b.text = "←  Inicio"
        b.textSize = 16f
        b.setPadding(0, dp(4), 0, dp(10))
        b.setOnClickListener { show("home") }
        root.addView(b)
    }

    private fun numEdit(label: String, decimal: Boolean = true): EditText {
        p(label)
        val e = EditText(this)
        e.inputType = InputType.TYPE_CLASS_NUMBER or (if (decimal) InputType.TYPE_NUMBER_FLAG_DECIMAL else 0)
        e.textSize = 18f
        root.addView(e)
        return e
    }

    private fun watch(e: EditText, f: (String) -> Unit) {
        e.addTextChangedListener(object : TextWatcher {
            override fun afterTextChanged(s: Editable?) { f(s?.toString() ?: "") }
            override fun beforeTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) {}
            override fun onTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) {}
        })
    }

    private fun field(label: String, key: String, def: String, decimal: Boolean = true): EditText {
        val e = numEdit(label, decimal)
        e.setText(Store.getS(this, key, def))
        watch(e) { Store.setS(this, key, it) }
        return e
    }

    private fun sw(text: String, key: String, def: Boolean) {
        val s = Switch(this)
        s.text = text
        s.textSize = 16f
        s.setPadding(0, dp(8), 0, dp(8))
        s.isChecked = Store.getB(this, key, def)
        s.setOnCheckedChangeListener { _, on -> Store.setB(this, key, on) }
        root.addView(s)
    }

    /** Botones de elección (uno marcado). */
    private fun opciones(items: List<Pair<String, String>>, actual: String, onSel: (String) -> Unit) {
        val r = row()
        r.setPadding(0, dp(4), 0, dp(4))
        val bs = ArrayList<Pair<Button, String>>()
        fun pintar(sel: String) {
            for ((b, v) in bs) {
                if (v == sel) { b.background = round(VERDE[0], 12); b.setTextColor(VERDE[1]); b.setTypeface(null, Typeface.BOLD) }
                else { b.background = round(NEUTRO, 12); b.setTextColor(GRIS[1]); b.setTypeface(null, Typeface.NORMAL) }
            }
        }
        for ((t, v) in items) {
            val b = Button(this)
            b.text = t
            b.isAllCaps = false
            b.textSize = 14f
            val lp = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            lp.setMargins(dp(3), 0, dp(3), 0)
            b.layoutParams = lp
            b.setOnClickListener { pintar(v); onSel(v) }
            r.addView(b)
            bs.add(Pair(b, v))
        }
        pintar(actual)
    }

    private fun num(e: EditText): Double? = e.text.toString().replace(".", "").replace(",", ".").trim().toDoubleOrNull()

    private fun isServiceOn(): Boolean {
        val s = Settings.Secure.getString(contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES) ?: return false
        return s.contains(packageName + "/")
    }

    private fun fechaHora(ts: Long): String = java.text.SimpleDateFormat("dd/MM HH:mm", java.util.Locale.US).format(java.util.Date(ts))

    // ---------- inicio ----------
    private fun home() {
        val head = row()
        val title = tv(head, "Al volante", 28f, true, null, 0)
        title.layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        val on = isServiceOn()
        val chip = TextView(this)
        chip.text = if (on) "● Lectura activa" else "● Lectura apagada"
        chip.textSize = 13f
        chip.setTextColor(if (on) VERDE[1] else Color.rgb(0x79, 0x1F, 0x1F))
        chip.background = round(if (on) VERDE[0] else Color.rgb(0xFC, 0xEB, 0xEB), 10)
        chip.setPadding(dp(10), dp(5), dp(10), dp(5))
        chip.setOnClickListener { show("conf") }
        head.addView(chip)

        // meta del día: sale de la planilla (lo que hay que hacer hoy para cubrir los gastos de la semana)
        if (!Plan.tiene(this)) {
            val box = card(AMBAR)
            tv(box, "Falta leer la planilla", 18f, true, AMBAR[1], 0)
            tv(box, if (Plan.url(this).isEmpty()) "Pegá el link de la pestaña \"Al volante\" en Configuración." else if (leyendoPlan) "Leyendo…" else "Todavía no la pude leer. Revisá que tengas internet.", 14f, false, AMBAR[2], 4)
            box.setOnClickListener { show("conf") }
        } else {
            val box = card(VERDE)
            tv(box, "Meta de hoy (para cubrir los gastos de la semana)", 13f, false, VERDE[2], 0)
            tv(box, Fmt.money(Plan.num(this, "meta_hoy", 0.0)), 28f, true, VERDE[1], 2)
            val llevas = Plan.num(this, "hoy_neto", 0.0)
            if (llevas > 0) {
                val falta = Plan.num(this, "meta_hoy", 0.0) - llevas
                tv(box, "Llevás " + Fmt.money(llevas) + (if (falta > 0) " · faltan " + Fmt.money(falta) else " · meta cumplida"), 15f, true, VERDE[1], 4)
            }
            val sem = Plan.num(this, "semana_meta", 0.0)
            val semN = Plan.num(this, "semana_neto", 0.0)
            if (sem > 0 && semN > 0) tv(box, "Semana: " + Fmt.money(semN) + " de " + Fmt.money(sem), 14f, false, VERDE[2], 2)
            nota("Planilla leída " + fechaHora(Plan.leidoTs(this)) + (if (leyendoPlan) " · actualizando…" else ""))
        }

        val m = row()
        metric(m, "Tu meta por hora", Fmt.money(Evaluator.metaAhora(this)))
        val ck = Plan.costoKm(this)
        metric(m, "Combustible por km", if (ck.isNaN()) "—" else Fmt.money(ck))

        val r1 = row()
        r1.setPadding(0, dp(6), 0, 0)
        val x = Evaluator.exig(this)
        tile(r1, "🎯", "Tu meta", Evaluator.EXIG_TXT[x] + " · zonas", VERDE) { show("vara") }
        tile(r1, "⚙", "Configuración", "Planilla, lectura, burbuja", GRIS) { show("conf") }
        if (on) btn("Apagar la lectura ahora (para usar el banco)") {
            val s = DidiReaderService.instance
            if (s != null) { s.apagar(); toast("Lectura apagada.") } else startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
            root.postDelayed({ show("home") }, 600)
        }
    }

    // ---------- tu meta ----------
    private fun vara() {
        back()
        h1("Tu meta")
        p("Cada pedido se calcula por tiempo: el precio dividido los minutos para ir a buscarlo más los minutos del viaje. Eso da cuánto paga por hora, y se compara con tu meta.")
        field("Meta por hora (en pesos)", "meta_hora", "12000", false)
        nota("Si lo dejás vacío, usa 12.000.")

        h2("¿Qué tan exigente?")
        opciones(listOf(Pair("Tranquilo", "0"), Pair("Normal", "1"), Pair("Exigente", "2")), Store.getS(this, "exig", "1")) {
            Store.setS(this, "exig", it)
        }
        nota("Tranquilo baja la meta un 10%; Exigente la sube un 15%.")

        h2("Colores")
        p("Rojo: menos del 85% de la meta · Amarillo: justo · Verde: llega a la meta · ★ 30% arriba · ★★ 60% arriba.")
        p("Violeta: el destino es en Provincia, pague lo que pague.")
        p("El combustible no cambia el color. Si la planilla tiene el costo por km, la burbuja lo muestra abajo, chiquito.")

        h2("Zonas")
        p("Microcentro en rojo (zona peatonal, Av. Córdoba, Alem, Av. Belgrano y 9 de Julio)")
        opciones(listOf(Pair("Sí", "1"), Pair("No", "0")), if (Store.getB(this, "micro_on", true)) "1" else "0") {
            Store.setB(this, "micro_on", it == "1")
        }
        p("Zona peligrosa en Capital (barrios populares, o cuando DiDi marca zona de riesgo): resta 15%, y más de noche, en efectivo o con pasajero nuevo")
        opciones(listOf(Pair("Influye", "1"), Pair("No influye", "0")), if (Store.getB(this, "zp_on", true)) "1" else "0") {
            Store.setB(this, "zp_on", it == "1")
        }
        p("Zonas aprendidas: suma un poco si el destino es una zona tuya, y resta si siempre dejás pasar los verdes que van ahí")
        opciones(listOf(Pair("Influye", "1"), Pair("No influye", "0")), if (Store.getB(this, "zona_dest", true)) "1" else "0") {
            Store.setB(this, "zona_dest", it == "1")
        }
    }

    // ---------- configuración ----------
    private fun conf() {
        back()
        h1("Configuración")

        h2("Planilla Presupuesto 2027")
        p("La app lee la pestaña \"Al volante\" cada vez que la abrís: la meta del día y el costo de combustible por km. No escribe nada en la planilla.")
        p("Link de la pestaña publicada:")
        val e = EditText(this)
        e.textSize = 14f
        e.hint = "https://docs.google.com/spreadsheets/d/e/…"
        e.setText(Store.getS(this, "plan_url", ""))
        watch(e) { Store.setS(this, "plan_url", it.trim()) }
        root.addView(e)
        if (Store.getS(this, "plan_url", "").isEmpty() && Plan.url(this).isNotEmpty()) nota("Vacío: usa el link que viene con la app.")
        btn("Leer la planilla ahora") { leerPlanilla(true) }
        if (Plan.tiene(this)) nota("Última lectura: " + fechaHora(Plan.leidoTs(this)) + " · calculada en la planilla: " + Plan.texto(this, "fecha"))

        h2("Lectura de DiDi")
        p(if (isServiceOn()) "Activa. Cuando entra un pedido aparece la burbuja arriba a la izquierda." else "Apagada. Activala para ver la burbuja.")
        if (Build.VERSION.SDK_INT < 30) p("⚠ Tu Android es anterior a la versión 11: no permite leer la tarjeta con foto, y DiDi no deja leerla como texto.")
        btn("Activar o desactivar la lectura") { startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) }
        btn("Probar la burbuja") {
            val s = DidiReaderService.instance
            if (s == null) toast("Primero activá la lectura de DiDi.") else { s.test(); toast("Mirá arriba a la izquierda.") }
        }
        sw("Leer la tarjeta con foto cuando DiDi no deja leer el texto", "ocr", true)
        field("Altura de la burbuja desde arriba", "overlay_y", "70", false)
        nota("La burbuja ocupa la mitad izquierda; la derecha queda libre para cancelar o rechazar en DiDi.")

        h2("Seguridad (para que no moleste al banco)")
        p("• La app solo mira DiDi: en cuanto lo reconoce, deja de recibir lo que pasa en las demás apps.")
        p("• Se apaga sola si DiDi no aparece en pantalla durante:")
        opciones(listOf(Pair("30 min", "30"), Pair("1 hora", "60"), Pair("2 horas", "120"), Pair("Nunca", "0")), Store.getS(this, "auto_off", "60")) {
            Store.setS(this, "auto_off", it)
        }
        p("• Antes de abrir el banco o Naranja X, tocá \"Apagar la lectura ahora\" en el inicio.")
        p("• Para prenderla rápido al empezar: en Ajustes > Accesibilidad > Al volante, activá el \"Acceso directo\" con las teclas de volumen.")
        btn("Que Samsung no la apague (batería sin restricciones)") {
            try {
                startActivity(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:" + packageName)))
            } catch (ex: Exception) {
                try { startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)) } catch (e2: Exception) { toast("No pude abrir el ajuste de batería.") }
            }
        }

        h2("Permisos")
        p("Si Android no te deja activar la lectura: tocá \"Abrir info de la app\", los tres puntitos de arriba y \"Permitir ajustes restringidos\".")
        btn("Abrir info de la app") {
            startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:" + packageName)))
        }

        h2("Zonas aprendidas")
        val nz = Zonas.cantidad()
        p(if (nz > 0) "Zonas peligrosas de Capital cargadas: " + nz + " barrios populares." else if (nz == 0) "No hay zonas peligrosas en esta versión." else "Cargando zonas peligrosas…")
        p("Para enseñarle tus zonas: prendé \"Modo aprender\", abrí el historial de viajes en DiDi y bajá despacio. Apagalo cuando termines. También podés leer capturas del historial.")
        sw("Modo aprender", "aprender", false)
        btn("Leer capturas del historial") {
            val i = Intent(Intent.ACTION_OPEN_DOCUMENT)
            i.addCategory(Intent.CATEGORY_OPENABLE)
            i.type = "image/*"
            i.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            startActivityForResult(i, 3)
        }
        p(Store.zonasResumen(this))
        btn("Borrar zonas aprendidas") {
            AlertDialog.Builder(this).setMessage("¿Borrar todas las zonas aprendidas?")
                .setPositiveButton("Borrar") { _, _ -> Store.clearZonas(this); show("conf") }
                .setNegativeButton("Cancelar", null).show()
        }

        h2("Diagnóstico")
        btn("Ver lo que leo de DiDi") { verLeido() }
    }

    // ---------- acciones ----------
    @Deprecated("Deprecated in Java")
    override fun onActivityResult(req: Int, res: Int, data: Intent?) {
        super.onActivityResult(req, res, data)
        if (req == 3 && res == RESULT_OK && data != null) {
            val uris = ArrayList<Uri>()
            val cd = data.clipData
            if (cd != null) { for (i in 0 until cd.itemCount) uris.add(cd.getItemAt(i).uri) }
            else { val d = data.data; if (d != null) uris.add(d) }
            if (uris.isNotEmpty()) leerCapturas(uris)
        }
    }

    private fun leerCapturas(uris: List<Uri>) {
        toast("Leyendo " + uris.size + " capturas…")
        val total = intArrayOf(0)
        fun next(i: Int) {
            if (i >= uris.size) {
                toast("Listo: sumé " + total[0] + " paradas nuevas a tus zonas.")
                show(screen)
                return
            }
            Ocr.read(this, uris[i]) { txt ->
                if (txt != null) total[0] += Store.learnLines(this, txt.split("\n"))
                next(i + 1)
            }
        }
        next(0)
    }

    private fun verLeido() {
        val pk = synchronized(DidiReaderService.seenPkgs) { DidiReaderService.seenPkgs.joinToString("\n") }
        val ll = DidiReaderService.lastLines
        val txt = "Versión " + (try { packageManager.getPackageInfo(packageName, 0).versionName } catch (e: Exception) { "?" }) +
            "\nDiDi reconocido como: " + Store.getS(this, "didi_pkg", "(todavía no)") +
            "\n\nApps que vi:\n" + (if (pk.isEmpty()) "(ninguna todavía)" else pk) +
            "\n\nÚltimo texto leído de DiDi:\n" + (if (ll.isEmpty()) "(nada todavía)" else ll.joinToString("\n"))
        val t = TextView(this)
        t.text = txt
        t.setTextIsSelectable(true)
        t.setPadding(dp(22), dp(10), dp(22), dp(10))
        val s = ScrollView(this)
        s.addView(t)
        AlertDialog.Builder(this).setTitle("Lo que leo").setView(s)
            .setPositiveButton("Copiar") { _, _ ->
                val cm = getSystemService(CLIPBOARD_SERVICE) as ClipboardManager
                cm.setPrimaryClip(ClipData.newPlainText("al-volante", txt))
                toast("Copiado. Pegámelo en el chat si algo no anda.")
            }
            .setNegativeButton("Cerrar", null).show()
    }
}
EOF_ALVOLANTE
mkdir -p "proj/app/src/main/java/com/pablo/alvolante"
cat > 'proj/app/src/main/java/com/pablo/alvolante/Model.kt' <<'EOF_ALVOLANTE'
package com.pablo.alvolante

import android.content.Context
import android.graphics.Color
import java.text.NumberFormat
import java.util.Calendar
import java.util.Locale

data class Pedido(
    val price: Double,
    val mult: String?,
    val pMin: Int,
    val pKm: Double,
    val tMin: Int,
    val tKm: Double,
    val origin: String?,
    val dest: String?,
    val originAddr: String?,
    val destAddr: String?,
    val rechazoLibre: Boolean = false,
    val efectivo: Boolean = false,
    val ptp: Boolean = false,
    val nuevo: Boolean = false,
    val riesgoDidi: Boolean = false
)

/** Lo que se averigua ubicando las direcciones (en segundo plano). */
data class Riesgo(
    val pendiente: Boolean,
    val peligro: String?,        // barrio popular de Capital donde cae el origen o el destino
    val provincia: Boolean?,     // destino en Provincia (null: no se sabe)
    val microcentro: Boolean     // destino en el microcentro
)

data class Eval(
    val porHora: Double,
    val meta: Double,
    val min: Int,
    val level: Int,
    val color: Int,
    val textColor: Int,
    val label: String,
    val aviso: String,
    val comb: Double,
    val scoreBase: Double
)

object Fmt {
    private val loc: Locale = Locale.forLanguageTag("es-AR")
    fun int(v: Long): String = NumberFormat.getIntegerInstance(loc).format(v)
    fun money(v: Double): String {
        if (v.isNaN() || v.isInfinite()) return "-"
        return (if (v < 0) "-" else "") + "\$" + NumberFormat.getIntegerInstance(loc).format(Math.round(Math.abs(v)))
    }
    fun num(v: Double, d: Int): String {
        val f = NumberFormat.getNumberInstance(loc)
        f.maximumFractionDigits = d
        f.minimumFractionDigits = 0
        return f.format(v)
    }
    /** Número con puntos de mil, sin signo de pesos (para la burbuja). */
    fun miles(v: Double): String = if (v.isNaN() || v.isInfinite()) "-" else NumberFormat.getIntegerInstance(loc).format(Math.round(v))
    fun pct(p: Int): String = if (p >= 0) "+" + p + "%" else "−" + (-p) + "%"
}

internal class Seg(val min: Int, val km: Double, val idx: Int)

object Parser {
    private val segRx = Regex("(\\d+)\\s*min\\.?\\s*\\(?\\s*([\\d.,]+)\\s*(km|m)\\b\\s*\\)?", RegexOption.IGNORE_CASE)
    private val priceLine = Regex("^[\\\$S]\\s*(\\d{1,3}(?:\\.\\d{3})+|\\d+)(?:,\\d{1,2})?$")
    private val priceAny = Regex("\\$\\s*([\\d.]+(?:,\\d{1,2})?)")
    private val multRx = Regex("(\\d+[.,]\\d+)\\s*x\\b")
    private val decDot = Regex("\\.\\d{1,2}$")
    val minRx = Regex("\\d+\\s*min", RegexOption.IGNORE_CASE)
    private val aceptarRx = Regex("Aceptar\\s*[\\\$S]\\s*(\\d{1,3}(?:\\.\\d{3})+|\\d+)", RegexOption.IGNORE_CASE)
    private val cpRx = Regex("\\bC(1\\d{3})(?:[A-Z]{3})?\\b")
    private val viajesRx = Regex("(\\d[\\d.]*)\\s*viajes", RegexOption.IGNORE_CASE)
    private val numStart = Regex("^\\d{1,5}\\s*,")
    private val calleRx = Regex("([^,]*?[A-Za-zÁÉÍÓÚÑáéíóúñ.]\\s+\\d{1,5})\\s*,")

    fun money(s: String): Double? = s.replace(".", "").replace(",", ".").toDoubleOrNull()

    fun clean(s: String): String = s.replace(Char(0xA0), ' ').replace(Char(0x202F), ' ').trim()

    /** "Tucumán 3231, CABA - Balvanera" -> "Balvanera" */
    fun barrioOf(line: String): String? {
        val i = line.lastIndexOf(" - ")
        if (i < 0) return null
        val b = line.substring(i + 3).trim()
        if (b.length < 3 || b.length > 40 || b.any { it.isDigit() }) return null
        return b
    }

    /** Barrio si DiDi lo da ("... - Balvanera"); si no, el código postal ("CP 1424"). */
    fun zonaOf(line: String): String? {
        val b = barrioOf(line)
        if (b != null) return b
        val m = cpRx.find(line) ?: return null
        return "CP " + m.groupValues[1]
    }

    fun isAddress(l: String): Boolean {
        if (zonaOf(l) == null) return false
        val u = l.uppercase()
        return l.contains(",") || u.contains("CABA") || u.contains("BUENOS AIRES")
    }

    /** Arma una dirección que el buscador de mapas de Android pueda ubicar. */
    fun geoQuery(addr: String?): String? {
        if (addr == null) return null
        val a = addr.replace(Regex("\\s*-\\s*N°\\s*\\S+"), "").replace("...", "").trim()
        val m = calleRx.findAll(a).lastOrNull() ?: return null
        val calle = m.groupValues[1].trim()
        val u = a.uppercase()
        val ciudad = when {
            cpRx.containsMatchIn(a) || u.contains("CABA") || u.contains("CDAD") -> "Ciudad Autónoma de Buenos Aires"
            else -> a.substring(m.range.last + 1).substringBefore(" - ").substringBefore(",").trim().ifEmpty { "Buenos Aires" }
        }
        return calle + ", " + ciudad + ", Argentina"
    }

    fun parse(raw: List<String>): Pedido? {
        val lines = raw.map { clean(it) }.filter { it.isNotEmpty() }
        val joined = lines.joinToString("  ")
        val segs = ArrayList<Seg>()
        var firstSeg = -1
        for (m in segRx.findAll(joined)) {
            val mins = m.groupValues[1].toIntOrNull() ?: continue
            val s = m.groupValues[2]
            val unit = m.groupValues[3].lowercase()
            val norm = when {
                s.contains(",") -> s.replace(".", "").replace(",", ".")
                unit == "km" && decDot.containsMatchIn(s) -> s
                else -> s.replace(".", "")
            }
            var d = norm.toDoubleOrNull() ?: continue
            if (unit == "m") d /= 1000.0
            if (firstSeg < 0) firstSeg = m.range.first
            segs.add(Seg(mins, d, m.range.first))
        }
        if (segs.size < 2) return null

        // Poné Tu Precio: vale el precio del botón "Aceptar", no las contraofertas
        var price: Double? = aceptarRx.find(joined)?.let { money(it.groupValues[1]) }
        val area = if (firstSeg > 0) joined.substring(0, firstSeg) else joined
        if (price == null) {
            for (l in area.split("  ")) {
                val m = priceLine.find(l.trim()) ?: continue
                price = money(m.groupValues[1])
                if (price != null) break
            }
        }
        if (price == null) {
            price = priceAny.findAll(area).mapNotNull { money(it.groupValues[1]) }.maxOrNull()
                ?: priceAny.findAll(joined).mapNotNull { money(it.groupValues[1]) }.maxOrNull()
        }
        val pr = price ?: return null
        if (pr < 100) return null

        var mult: String? = null
        for (l in lines) {
            val m = multRx.find(l)
            if (m != null) { mult = m.groupValues[1]; break }
        }
        val low = joined.lowercase()
        val libre = low.contains("rechazo permitido")
        val efectivo = low.contains("efectivo")
        val ptp = low.contains("poné tu precio") || low.contains("pone tu precio")
        val riesgo = low.contains("zona de riesgo")
        val vj = viajesRx.find(joined)?.groupValues?.get(1)?.replace(".", "")?.toIntOrNull()
        val nuevo = low.contains("nuevo usuario") || low.contains("pasajero nuevo") || (vj != null && vj < 20)

        // direcciones: si el OCR partió la dirección en dos renglones, se juntan
        val addrs = ArrayList<String>()
        for (i in lines.indices) {
            val l = lines[i]
            if (!isAddress(l)) continue
            if (numStart.containsMatchIn(l) && i > 0 && !isAddress(lines[i - 1])) addrs.add(lines[i - 1] + " " + l) else addrs.add(l)
        }
        val p = segs[0]
        val t = segs[1]
        val oA = addrs.getOrNull(0)
        val dA = addrs.getOrNull(1)
        return Pedido(pr, mult, p.min, p.km, t.min, t.km, oA?.let { zonaOf(it) }, dA?.let { zonaOf(it) }, oA, dA,
            libre, efectivo, ptp, nuevo, riesgo)
    }
}




/**
 * Cómo se decide si un pedido conviene (versión 3, simple).
 *
 * Por hora = precio ÷ (minutos para buscarlo + minutos del viaje) × 60.
 * Se compara con tu meta por hora (12.000 pesos de entrada) corrida por Tranquilo / Normal / Exigente.
 * El combustible NO entra en el color: se muestra aparte, chiquito, con el costo por km de la planilla.
 * Destino en Provincia: burbuja violeta. Destino en el microcentro: rojo.
 * Zonas peligrosas: solo barrios populares de Capital. Zonas aprendidas: ajuste chico.
 */
object Evaluator {
    val NIVEL_BG = intArrayOf(
        Color.rgb(0xA3, 0x2D, 0x2D),
        Color.rgb(0xFA, 0xC7, 0x75),
        Color.rgb(0x63, 0x99, 0x22),
        Color.rgb(0x3B, 0x6D, 0x11),
        Color.rgb(0x17, 0x34, 0x04)
    )
    val NIVEL_FG = intArrayOf(
        Color.rgb(0xFC, 0xEB, 0xEB),
        Color.rgb(0x41, 0x24, 0x02),
        Color.rgb(0x17, 0x34, 0x04),
        Color.rgb(0xEA, 0xF3, 0xDE),
        Color.rgb(0xEA, 0xF3, 0xDE)
    )
    val NIVEL_TXT = arrayOf("No conviene", "Justo", "Conviene", "★ Muy bueno", "★★ Excelente")
    val VIOLETA_BG = Color.rgb(0x5B, 0x2F, 0xB8)
    val VIOLETA_FG = Color.rgb(0xF3, 0xEE, 0xFF)

    /** Tranquilo, Normal, Exigente: cuánto se corre la meta por hora. */
    val EXIG = doubleArrayOf(0.90, 1.0, 1.15)
    val EXIG_TXT = arrayOf("Tranquilo", "Normal", "Exigente")

    fun exig(c: Context): Int = Store.getS(c, "exig", "1").toIntOrNull()?.coerceIn(0, 2) ?: 1

    /** Meta por hora que cargaste (12.000 pesos si no cargaste nada). */
    fun metaBase(c: Context): Double {
        val t = Store.getS(c, "meta_hora", "").replace(".", "").replace(",", "").replace("$", "").trim()
        val v = t.toDoubleOrNull()
        return if (v != null && v >= 1000) v else 12000.0
    }

    fun metaAhora(c: Context): Double = metaBase(c) * EXIG[exig(c)]

    fun nivel(score: Double): Int = when {
        score >= 1.6 -> 4
        score >= 1.3 -> 3
        score >= 1.0 -> 2
        score >= 0.85 -> 1
        else -> 0
    }

    fun nocheAhora(): Boolean {
        val h = Calendar.getInstance().get(Calendar.HOUR_OF_DAY)
        return h >= 21 || h < 6
    }

    fun eval(c: Context, p: Pedido, r: Riesgo?): Eval {
        val min = (p.pMin + p.tMin).coerceAtLeast(1)
        val porHora = p.price * 60.0 / min
        val meta = metaAhora(c)
        val base = if (meta > 0) porHora / meta else 1.0
        var score = base
        val avisos = ArrayList<String>()

        // zonas aprendidas (ajuste chico)
        if (Store.getB(c, "zona_dest", true) && p.dest != null) {
            val z = Store.zonaFactor(c, p.dest)
            score *= (1 + z.first)
            if (z.second.isNotEmpty()) avisos.add(z.second)
        }

        // zona peligrosa: solo Capital
        if (Store.getB(c, "zp_on", true) && (r?.peligro != null || p.riesgoDidi)) {
            var d = 0.15
            if (nocheAhora()) d += 0.10
            if (p.efectivo) d += 0.05
            if (p.nuevo) d += 0.10
            score *= (1 - d)
            avisos.add(0, "⚠ Zona peligrosa" + (r?.peligro?.let { ": " + it } ?: ""))
        }

        var level = nivel(score)
        var bg = NIVEL_BG[level]
        var fg = NIVEL_FG[level]
        var label = NIVEL_TXT[level]

        val micro = r?.microcentro == true || (p.dest != null && Store.key(p.dest) == "microcentro")
        if (micro && Store.getB(c, "micro_on", true)) {
            level = 0; bg = NIVEL_BG[0]; fg = NIVEL_FG[0]; label = "Microcentro"
        }

        val prov = r?.provincia ?: Lugar.cabaTexto(p.destAddr, p.dest)?.let { !it }
        if (prov == true) {
            bg = VIOLETA_BG; fg = VIOLETA_FG; label = "Provincia"
        }

        val ck = Plan.costoKm(c)
        val comb = if (ck.isNaN()) Double.NaN else ck * (p.pKm + p.tKm)
        return Eval(porHora, meta, min, level, bg, fg, label, avisos.take(2).joinToString(" · "), comb, base)
    }
}
EOF_ALVOLANTE
mkdir -p "proj/app/src/main/java/com/pablo/alvolante"
cat > 'proj/app/src/main/java/com/pablo/alvolante/Plan.kt' <<'EOF_ALVOLANTE'
package com.pablo.alvolante

import android.content.Context
import android.os.Handler
import android.os.Looper
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL

/**
 * Lo que la app lee de la planilla Presupuesto 2027 (pestaña "Al volante", publicada como CSV).
 * De la planilla salen la meta del día (para cubrir los gastos de la semana) y el costo de combustible por km.
 * La app solo lee; nunca escribe en la planilla.
 */
object Plan {
    /** Link de la pestaña "Al volante" publicada en la web como CSV. Se puede cambiar en Configuración. */
    const val URL_DEF = "https://docs.google.com/spreadsheets/d/e/2PACX-1vSS9IHZ3G6iz1Xh0zKj8iZDPq4KD_T2cYNkpLOVd7gRygNPU-7JOSbKWK8_EaZ4eqplQhvmLiiHMWy6/pub?gid=3004&single=true&output=csv"

    private val h = Handler(Looper.getMainLooper())
    @Volatile private var cache: JSONObject? = null

    fun url(c: Context): String {
        val u = Store.getS(c, "plan_url", "").trim()
        return if (u.isNotEmpty()) u else if (URL_DEF.startsWith("http")) URL_DEF else ""
    }

    private fun datos(c: Context): JSONObject {
        cache?.let { return it }
        val o = try { JSONObject(Store.getS(c, "plan_json", "{}")) } catch (e: Exception) { JSONObject() }
        cache = o
        return o
    }

    fun tiene(c: Context): Boolean = datos(c).has("meta_hoy")
    fun num(c: Context, k: String, def: Double): Double {
        val v = datos(c).optDouble(k, Double.NaN)
        return if (v.isNaN()) def else v
    }
    fun texto(c: Context, k: String): String = datos(c).optString(k, "")
    fun leidoTs(c: Context): Long = Store.getS(c, "plan_ts", "0").toLongOrNull() ?: 0L

    /** Costo de combustible por km según la planilla (NaN si la planilla no lo trae). Solo informativo. */
    fun costoKm(c: Context): Double = num(c, "costo_km", Double.NaN)

    /** Lee la planilla en segundo plano y avisa en el hilo principal: (ok, mensaje). */
    fun actualizar(c: Context, cb: (Boolean, String) -> Unit) {
        val u = url(c)
        if (u.isEmpty()) { cb(false, "Falta el link de la planilla."); return }
        val app = c.applicationContext
        Thread {
            var ok = false
            var msg: String
            try {
                val txt = bajar(csvUrl(u))
                val o = parse(txt)
                if (o.has("meta_hoy")) {
                    Store.setS(app, "plan_json", o.toString())
                    Store.setS(app, "plan_ts", System.currentTimeMillis().toString())
                    cache = o
                    ok = true
                    msg = "Planilla leída."
                } else {
                    msg = "El link no es la pestaña \"Al volante\"."
                }
            } catch (e: Exception) {
                msg = "No pude leer la planilla (sin internet o link equivocado)."
            }
            val r = ok; val m = msg
            h.post { cb(r, m) }
        }.start()
    }

    /** Acepta el link de "Publicar en la web" en cualquier formato y pide el CSV. */
    fun csvUrl(u: String): String {
        var s = u.trim()
        if (s.contains("/pubhtml")) s = s.replace("/pubhtml", "/pub")
        if (s.contains("output=")) s = s.replace(Regex("output=[a-z]+"), "output=csv")
        else s += (if (s.contains("?")) "&" else "?") + "output=csv"
        return s
    }

    private fun bajar(u: String): String {
        var url = u
        for (i in 0..4) {
            val con = URL(url).openConnection() as HttpURLConnection
            con.connectTimeout = 10000
            con.readTimeout = 10000
            con.instanceFollowRedirects = false
            con.setRequestProperty("User-Agent", "AlVolante")
            val code = con.responseCode
            if (code in 300..399) {
                val loc = con.getHeaderField("Location") ?: throw Exception("sin destino")
                if (!loc.startsWith("https://")) throw Exception("redirección insegura")
                url = loc
                con.disconnect()
                continue
            }
            if (code != 200) throw Exception("HTTP " + code)
            val t = con.inputStream.bufferedReader().use { it.readText() }
            con.disconnect()
            return t
        }
        throw Exception("demasiadas redirecciones")
    }

    private val clave = Regex("^[a-z][a-z0-9_]*$")

    /** CSV de dos columnas útiles: clave, valor. Lo demás se ignora. */
    fun parse(csv: String): JSONObject {
        val o = JSONObject()
        for (line in csv.split('\n')) {
            val f = campos(line.trimEnd('\r'))
            if (f.size < 2) continue
            val k = f[0].trim()
            if (!clave.matches(k)) continue
            val raw = f[1].trim()
            val n = numero(raw)
            if (n != null) o.put(k, n) else if (raw.isNotEmpty()) o.put(k, raw)
        }
        return o
    }

    private fun numero(s: String): Double? {
        var t = s.replace("$", "").replace(" ", "").replace(" ", "")
        if (t.isEmpty()) return null
        if (t.contains(",") && t.contains(".")) {
            t = if (t.lastIndexOf(',') > t.lastIndexOf('.')) t.replace(".", "").replace(",", ".") else t.replace(",", "")
        } else if (t.contains(",")) {
            t = t.replace(",", ".")
        }
        return t.toDoubleOrNull()
    }

    private fun campos(l: String): List<String> {
        val out = ArrayList<String>()
        val sb = StringBuilder()
        var q = false
        var i = 0
        while (i < l.length) {
            val ch = l[i]
            if (q) {
                if (ch == '"') {
                    if (i + 1 < l.length && l[i + 1] == '"') { sb.append('"'); i++ } else q = false
                } else sb.append(ch)
            } else {
                when (ch) {
                    '"' -> q = true
                    ',' -> { out.add(sb.toString()); sb.setLength(0) }
                    else -> sb.append(ch)
                }
            }
            i++
        }
        out.add(sb.toString())
        return out
    }
}
EOF_ALVOLANTE
mkdir -p "proj/app/src/main/java/com/pablo/alvolante"
cat > 'proj/app/src/main/java/com/pablo/alvolante/Store.kt' <<'EOF_ALVOLANTE'
package com.pablo.alvolante

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.text.Normalizer
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale

/** Lo que la app guarda en el teléfono: ajustes y zonas aprendidas (no guarda historial de viajes). */
object Store {
    private fun file(c: Context, n: String) = File(c.filesDir, n)
    private fun obj(c: Context, n: String): JSONObject = try { JSONObject(file(c, n).readText()) } catch (e: Exception) { JSONObject() }
    private fun arr(c: Context, n: String): JSONArray = try { JSONArray(file(c, n).readText()) } catch (e: Exception) { JSONArray() }
    private fun save(c: Context, n: String, s: String) { try { file(c, n).writeText(s) } catch (e: Exception) { } }
    private fun prefs(c: Context) = c.getSharedPreferences("cfg", Context.MODE_PRIVATE)

    fun getS(c: Context, k: String, def: String = ""): String = prefs(c).getString(k, null) ?: def
    fun setS(c: Context, k: String, v: String) { prefs(c).edit().putString(k, v).apply() }
    fun getD(c: Context, k: String, def: Double): Double = getS(c, k, "").replace(",", ".").trim().toDoubleOrNull() ?: def
    fun getB(c: Context, k: String, def: Boolean): Boolean = prefs(c).getBoolean(k, def)
    fun setB(c: Context, k: String, v: Boolean) { prefs(c).edit().putBoolean(k, v).apply() }

    private val dfDia = SimpleDateFormat("yyyy-MM-dd", Locale.US)
    fun today(): String = dfDia.format(Date())
    fun dia(ts: Long): String = dfDia.format(Date(ts))
    private fun hm(ts: Long): String = SimpleDateFormat("HH:mm", Locale.US).format(Date(ts))
    fun hora(ts: Long): String = hm(ts)
    private fun horaDe(ts: Long): Int { val cal = Calendar.getInstance(); cal.timeInMillis = ts; return cal.get(Calendar.HOUR_OF_DAY) }
    fun key(s: String): String = Normalizer.normalize(s.trim().lowercase(Locale.ROOT), Normalizer.Form.NFD)
        .replace(Regex("\\p{Mn}+"), "").replace(Regex("\\s+"), " ")

    // ---------- zonas aprendidas del historial ----------
    private fun bump(b: JSONObject, barrio: String) {
        val k = key(barrio)
        val o = b.optJSONObject(k) ?: JSONObject().put("n", barrio).put("c", 0)
        o.put("c", o.getInt("c") + 1)
        b.put(k, o)
    }

    @Synchronized fun learnLines(c: Context, lines: List<String>): Int {
        val z = obj(c, "zonas.json")
        val b = z.optJSONObject("b") ?: JSONObject()
        val s = z.optJSONObject("s") ?: JSONObject()
        var n = 0
        for (raw in lines) {
            val l = Parser.clean(raw)
            if (!Parser.isAddress(l)) continue
            val barrio = Parser.zonaOf(l) ?: continue
            val sig = key(l)
            if (s.has(sig)) continue
            s.put(sig, 1)
            bump(b, barrio)
            n++
        }
        if (n > 0) {
            z.put("b", b)
            z.put("s", s)
            save(c, "zonas.json", z.toString())
        }
        return n
    }

    @Synchronized fun addTrip(c: Context, origin: String?, dest: String?) {
        val z = obj(c, "zonas.json")
        val b = z.optJSONObject("b") ?: JSONObject()
        origin?.let { bump(b, it) }
        dest?.let { bump(b, it) }
        z.put("b", b)
        save(c, "zonas.json", z.toString())
    }

    fun familiarity(c: Context, barrio: String?): Double? {
        if (barrio == null) return null
        val b = obj(c, "zonas.json").optJSONObject("b") ?: return null
        var total = 0
        var max = 0
        for (k in b.keys()) {
            val n = b.getJSONObject(k).getInt("c")
            total += n
            if (n > max) max = n
        }
        if (total < 10 || max == 0) return null
        val n = b.optJSONObject(key(barrio))?.getInt("c") ?: 0
        return Math.sqrt(n.toDouble() / max)
    }

    /**
     * Zona de destino aprendida (ajuste chico):
     * suma hasta 5% si es una zona tuya; resta hasta 20% si dejás pasar casi todos los verdes que van ahí.
     */
    fun zonaFactor(c: Context, zona: String): Pair<Double, String> {
        var delta = 0.0
        val motivos = ArrayList<String>()
        val fam = familiarity(c, zona)
        if (fam != null && fam >= 0.3) { delta += 0.05 * fam; motivos.add(if (fam >= 0.6) "zona tuya" else "zona conocida") }
        val d = obj(c, "destinos.json").optJSONObject(key(zona))
        if (d != null) {
            val v = d.optInt("v", 0)
            val t = d.optInt("t", 0).coerceAtMost(v)
            if (v >= 3) {
                val pen = 0.20 * (v - t) / v
                if (pen >= 0.04) { delta -= pen; motivos.add("no solés ir") }
            }
        }
        return Pair(delta, motivos.joinToString(" · "))
    }

    /** Un pedido verde que va a esta zona (cuenta una vez por pedido). */
    @Synchronized fun verde(c: Context, zona: String?) {
        if (zona == null) return
        val o = obj(c, "destinos.json")
        val k = key(zona)
        val d = o.optJSONObject(k) ?: JSONObject().put("n", zona)
        d.put("v", d.optInt("v", 0) + 1)
        o.put(k, d)
        save(c, "destinos.json", o.toString())
    }

    /** Tomaste el pedido: suma a tus zonas y, si era verde, cuenta como tomado para esa zona de destino. */
    @Synchronized fun tomado(c: Context, origen: String?, destino: String?, eraVerde: Boolean) {
        addTrip(c, origen, destino)
        if (!eraVerde || destino == null) return
        val o = obj(c, "destinos.json")
        val k = key(destino)
        val d = o.optJSONObject(k) ?: JSONObject().put("n", destino)
        d.put("t", d.optInt("t", 0) + 1)
        o.put(k, d)
        save(c, "destinos.json", o.toString())
    }

    /**
     * Una sola vez: pasa lo aprendido del historial viejo de pedidos (versiones 2.x) a los contadores
     * por zona. El historial viejo no se usa más.
     */
    @Synchronized fun migrar(c: Context) {
        if (getB(c, "migr_v3", false)) return
        try {
            val a = arr(c, "pedidos.json")
            val o = obj(c, "destinos.json")
            for (i in 0 until a.length()) {
                val p = a.getJSONObject(i)
                val dz = p.optString("d")
                if (dz.isEmpty() || p.optInt("lv", 0) < 2) continue
                val k = key(dz)
                val d = o.optJSONObject(k) ?: JSONObject().put("n", dz)
                d.put("v", d.optInt("v", 0) + 1)
                if (p.optBoolean("acc")) d.put("t", d.optInt("t", 0) + 1)
                o.put(k, d)
            }
            save(c, "destinos.json", o.toString())
            for (n in listOf("pedidos.json", "pantallas.json", "geo.json")) file(c, n).delete()
        } catch (e: Exception) { }
        setB(c, "migr_v3", true)
    }

    fun zonasResumen(c: Context): String {
        val b = obj(c, "zonas.json").optJSONObject("b") ?: return "Todavía no aprendí tus zonas."
        val l = ArrayList<Pair<String, Int>>()
        for (k in b.keys()) {
            val o = b.getJSONObject(k)
            l.add(Pair(o.getString("n"), o.getInt("c")))
        }
        if (l.isEmpty()) return "Todavía no aprendí tus zonas."
        l.sortByDescending { it.second }
        var total = 0
        for (x in l) total += x.second
        val max = l[0].second
        val sb = StringBuilder("Aprendí " + total + " paradas en " + l.size + " zonas. Las más tuyas:")
        for (x in l.take(12)) {
            val bars = "█".repeat(maxOf(1, (8.0 * x.second / max).toInt()))
            sb.append("\n").append(bars).append(" ").append(x.first).append(" (").append(x.second).append(")")
        }
        return sb.toString()
    }

    fun clearZonas(c: Context) { file(c, "zonas.json").delete(); file(c, "destinos.json").delete() }

    /** Borra lo que dejaron versiones viejas (combustible, jornada, informe). */
    fun limpiarViejo(c: Context) {
        if (!getB(c, "limpio_v2", false)) {
            for (n in listOf("cargas.json", "tablero.json", "online.json", "pagos.json")) file(c, n).delete()
            prefs(c).edit().remove("obj_h").remove("obj_km").remove("use_h").remove("use_km").remove("kml_manual").remove("tanque").apply()
            setB(c, "limpio_v2", true)
        }
        migrar(c)
    }
}
EOF_ALVOLANTE
mkdir -p "proj/app/src/main/java/com/pablo/alvolante"
cat > 'proj/app/src/main/java/com/pablo/alvolante/Zonas.kt' <<'EOF_ALVOLANTE'
package com.pablo.alvolante

import android.content.Context
import android.location.Address
import android.location.Geocoder
import android.os.Handler
import android.os.Looper
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.Locale

internal class Poli(val nombre: String, val minX: Double, val minY: Double, val maxX: Double, val maxY: Double, val p: DoubleArray)

/** Zonas peligrosas: polígonos oficiales de barrios populares de la Ciudad, guardados dentro de la app. */
object Zonas {
    @Volatile private var polis: List<Poli>? = null
    @Volatile private var cargando = false
    private val h = Handler(Looper.getMainLooper())

    fun cantidad(): Int = polis?.size ?: -1

    fun cargar(c: Context) {
        if (polis != null || cargando) return
        cargando = true
        Thread {
            val out = ArrayList<Poli>()
            try {
                val txt = c.assets.open("zonas.json").bufferedReader().use { it.readText() }
                val a = JSONArray(txt)
                for (i in 0 until a.length()) {
                    val o = a.getJSONObject(i)
                    val b = o.getJSONArray("b")
                    val pa = o.getJSONArray("p")
                    val d = DoubleArray(pa.length())
                    for (j in 0 until pa.length()) d[j] = pa.getDouble(j)
                    out.add(Poli(o.optString("n", "Barrio popular"), b.getDouble(0), b.getDouble(1), b.getDouble(2), b.getDouble(3), d))
                }
            } catch (e: Exception) { }
            polis = out
            cargando = false
        }.start()
    }

    private fun dentro(x: Double, y: Double, p: DoubleArray): Boolean {
        var inside = false
        val n = p.size / 2
        var j = n - 1
        for (i in 0 until n) {
            val xi = p[2 * i]; val yi = p[2 * i + 1]; val xj = p[2 * j]; val yj = p[2 * j + 1]
            if ((yi > y) != (yj > y) && x < (xj - xi) * (y - yi) / (yj - yi) + xi) inside = !inside
            j = i
        }
        return inside
    }

    /** Distancia aproximada en metros del punto al borde del polígono. */
    private fun distBorde(x: Double, y: Double, p: DoubleArray): Double {
        val kx = 111320.0 * Math.cos(Math.toRadians(y))
        val ky = 110540.0
        var best = Double.MAX_VALUE
        val n = p.size / 2
        for (i in 0 until n) {
            val j = (i + 1) % n
            val ax = (p[2 * i] - x) * kx; val ay = (p[2 * i + 1] - y) * ky
            val bx = (p[2 * j] - x) * kx; val by = (p[2 * j + 1] - y) * ky
            val dx = bx - ax; val dy = by - ay
            val len = dx * dx + dy * dy
            var t = if (len > 0) -(ax * dx + ay * dy) / len else 0.0
            t = t.coerceIn(0.0, 1.0)
            val px = ax + t * dx; val py = ay + t * dy
            val d = Math.sqrt(px * px + py * py)
            if (d < best) best = d
        }
        return best
    }

    /** Devuelve (nombre del barrio si cae adentro, true si está a menos de 150 m). */
    fun chequear(lat: Double, lon: Double): Pair<String?, Boolean> {
        val ps = polis ?: return Pair(null, false)
        var cerca = false
        val m = 0.0016
        for (p in ps) {
            if (lon < p.minX - m || lon > p.maxX + m || lat < p.minY - m || lat > p.maxY + m) continue
            if (dentro(lon, lat, p.p)) return Pair(p.nombre, true)
            if (!cerca && distBorde(lon, lat, p.p) < 150) cerca = true
        }
        return Pair(null, cerca)
    }

    // ---------- ubicar direcciones (con caché) ----------
    private fun cacheFile(c: Context) = File(c.filesDir, "geo2.json")
    @Synchronized private fun cacheGet(c: Context, k: String): String? = try { JSONObject(cacheFile(c).readText()).optString(k, "").ifEmpty { null } } catch (e: Exception) { null }
    @Synchronized private fun cachePut(c: Context, k: String, v: String) {
        val o = try { JSONObject(cacheFile(c).readText()) } catch (e: Exception) { JSONObject() }
        if (o.length() > 3000) return
        o.put(k, v)
        try { cacheFile(c).writeText(o.toString()) } catch (e: Exception) { }
    }

    /** Punto ubicado: latitud, longitud y si cae en Capital (null si no se sabe). */
    class Geo(val lat: Double, val lon: Double, val caba: Boolean?)

    @Suppress("DEPRECATION")
    private fun ubicar(c: Context, q: String): Geo? {
        val k = Store.key(q)
        val cached = cacheGet(c, k)
        if (cached != null) {
            if (cached == "x") return null
            val parts = cached.split(",")
            if (parts.size >= 3) return Geo(parts[0].toDouble(), parts[1].toDouble(), when (parts[2]) { "1" -> true; "0" -> false; else -> null })
        }
        return try {
            val r = Geocoder(c, Locale.forLanguageTag("es-AR")).getFromLocationName(q, 1)
            if (r != null && r.isNotEmpty()) {
                val a = r[0]
                val cb = Lugar.cabaDe(a)
                cachePut(c, k, a.latitude.toString() + "," + a.longitude + "," + (when (cb) { true -> "1"; false -> "0"; else -> "?" }))
                Geo(a.latitude, a.longitude, cb)
            } else { cachePut(c, k, "x"); null }
        } catch (e: Exception) { null }
    }

    /** Ubica origen y destino en segundo plano: Provincia, microcentro y zona peligrosa (solo Capital). */
    fun evaluar(c: Context, p: Pedido, cb: (Riesgo) -> Unit) {
        cargar(c)
        val provTexto = Lugar.cabaTexto(p.destAddr, p.dest)?.let { !it }
        if (!Geocoder.isPresent()) { cb(Riesgo(false, null, provTexto, false)); return }
        Thread {
            var peligro: String? = null
            var prov = provTexto
            var micro = false
            for (i in 0..1) {
                val addr = if (i == 0) p.originAddr else p.destAddr
                val zona = if (i == 0) p.origin else p.dest
                val q = Parser.geoQuery(addr) ?: continue
                val g = ubicar(c, q) ?: continue
                val enCaba = g.caba ?: Lugar.cabaTexto(addr, zona) ?: Lugar.dentroCaba(g.lat, g.lon)
                if (i == 1) {
                    if (g.caba != null) prov = !g.caba
                    micro = Lugar.enMicrocentro(g.lat, g.lon)
                }
                if (enCaba && peligro == null) {
                    var tries = 0
                    while (polis == null && tries < 30) { Thread.sleep(100); tries++ }
                    val res = chequear(g.lat, g.lon)
                    if (res.first != null) peligro = res.first
                }
            }
            val r = Riesgo(false, peligro, prov, micro)
            h.post { cb(r) }
        }.start()
    }
}

/** Capital o Provincia, y el microcentro. */
object Lugar {
    private val BARRIOS = listOf(
        "agronomia", "almagro", "balvanera", "barracas", "belgrano", "boedo", "caballito", "chacarita", "coghlan",
        "colegiales", "constitucion", "flores", "floresta", "la boca", "boca", "la paternal", "paternal", "liniers",
        "mataderos", "monte castro", "montserrat", "monserrat", "nueva pompeya", "pompeya", "nunez", "palermo",
        "parque avellaneda", "parque chacabuco", "parque chas", "parque patricios", "puerto madero", "recoleta",
        "retiro", "saavedra", "san cristobal", "san nicolas", "san telmo", "velez sarsfield", "versalles",
        "villa crespo", "villa del parque", "villa devoto", "villa general mitre", "villa lugano", "villa luro",
        "villa ortuzar", "villa pueyrredon", "villa real", "villa riachuelo", "villa santa rita", "villa soldati",
        "villa urquiza", "microcentro", "barrio norte", "once", "abasto", "tribunales", "congreso", "las canitas",
        "bajo belgrano", "bajo flores", "parque centenario", "distrito tecnologico", "botanico", "palermo chico",
        "plaza de mayo", "catalinas", "barrio 31", "villa 31", "lugano", "soldati", "devoto", "urquiza", "ciudad autonoma de buenos aires"
    )
    private val cpCaba = Regex("\\bC1\\d{3}")
    private val cpProv = Regex("\\b[B]\\d{4}")

    /** Por el texto de DiDi: true Capital, false Provincia, null no se sabe. */
    fun cabaTexto(addr: String?, zona: String?): Boolean? {
        val u = (addr ?: "").uppercase()
        if (u.contains("CABA") || u.contains("CAPITAL FEDERAL") || u.contains("CIUDAD AUTÓNOMA") || u.contains("CIUDAD AUTONOMA") || u.contains("CDAD")) return true
        if (cpCaba.containsMatchIn(u)) return true
        if (cpProv.containsMatchIn(u) || u.contains("PROVINCIA DE BUENOS AIRES") || u.contains("PCIA")) return false
        if (zona == null) return null
        if (zona.startsWith("CP ")) return true
        val k = Store.key(zona)
        if (k == "centro" || k.isEmpty()) return null
        return BARRIOS.any { k == it || k.startsWith("$it ") }
    }

    /** Por lo que devuelve el buscador de direcciones de Android. */
    fun cabaDe(a: Address): Boolean? {
        val adm = Store.key(a.adminArea ?: "")
        val sub = Store.key(a.subAdminArea ?: "")
        val loc = Store.key(a.locality ?: "")
        val cp = (a.postalCode ?: "").uppercase()
        if (adm.contains("autonoma") || adm.contains("capital federal") || adm.contains("caba")) return true
        if (cp.startsWith("C1")) return true
        if (cp.startsWith("B")) return false
        if (adm.contains("provincia") || sub.contains("partido")) return false
        if (adm == "buenos aires") return if (loc == "buenos aires") true else if (loc.isNotEmpty()) false else null
        return null
    }

    /** Último recurso: caja aproximada de la Capital (General Paz y Riachuelo). */
    fun dentroCaba(lat: Double, lon: Double): Boolean = lat > -34.706 && lat < -34.527 && lon > -58.532 && lon < -58.335

    /** Microcentro: Av. Córdoba, L. N. Alem / Paseo Colón, Av. Belgrano y la 9 de Julio. */
    private val MICRO = doubleArrayOf(
        -58.3815, -34.5990,
        -58.3713, -34.5985,
        -58.3688, -34.6040,
        -58.3690, -34.6128,
        -58.3808, -34.6131
    )

    fun enMicrocentro(lat: Double, lon: Double): Boolean {
        var inside = false
        val p = MICRO
        val n = p.size / 2
        var j = n - 1
        for (i in 0 until n) {
            val xi = p[2 * i]; val yi = p[2 * i + 1]; val xj = p[2 * j]; val yj = p[2 * j + 1]
            if ((yi > lat) != (yj > lat) && lon < (xj - xi) * (lat - yi) / (yj - yi) + xi) inside = !inside
            j = i
        }
        return inside
    }
}
EOF_ALVOLANTE
mkdir -p "proj/app/src/main/res/drawable"
cat > 'proj/app/src/main/res/drawable/ic_launcher.xml' <<'EOF_ALVOLANTE'
<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="108dp" android:height="108dp"
    android:viewportWidth="108" android:viewportHeight="108">
    <path android:fillColor="#1B1E22" android:pathData="M0,0h108v108h-108z" />
    <path android:fillColor="#2B2F35" android:pathData="M40,12h28a8,8 0 0 1 8,8v68a8,8 0 0 1 -8,8h-28a8,8 0 0 1 -8,-8v-68a8,8 0 0 1 8,-8z" />
    <path android:fillColor="#E0392B" android:pathData="M44,32a10,10 0 1,0 20,0a10,10 0 1,0 -20,0z" />
    <path android:fillColor="#F2C200" android:pathData="M44,54a10,10 0 1,0 20,0a10,10 0 1,0 -20,0z" />
    <path android:fillColor="#1F9D55" android:pathData="M44,76a10,10 0 1,0 20,0a10,10 0 1,0 -20,0z" />
</vector>
EOF_ALVOLANTE
mkdir -p "proj/app/src/main/res/values"
cat > 'proj/app/src/main/res/values/strings.xml' <<'EOF_ALVOLANTE'
<?xml version="1.0" encoding="utf-8"?>
<resources>
    <string name="a11y_label">Al volante: semáforo de DiDi</string>
    <string name="a11y_desc">Lee el precio, los minutos y los km de los pedidos de DiDi para mostrarte un semáforo arriba de la pantalla. Solo mira DiDi y solo lee: no toca, no acepta ni rechaza nada. Se apaga sola si no usás DiDi por un rato.</string>
</resources>
EOF_ALVOLANTE
mkdir -p "proj/app/src/main/res/xml"
cat > 'proj/app/src/main/res/xml/accessibility_config.xml' <<'EOF_ALVOLANTE'
<?xml version="1.0" encoding="utf-8"?>
<accessibility-service xmlns:android="http://schemas.android.com/apk/res/android"
    android:accessibilityEventTypes="typeWindowStateChanged|typeWindowContentChanged|typeWindowsChanged"
    android:accessibilityFeedbackType="feedbackGeneric"
    android:accessibilityFlags="flagRetrieveInteractiveWindows|flagIncludeNotImportantViews|flagReportViewIds"
    android:canRetrieveWindowContent="true"
    android:canTakeScreenshot="true"
    android:notificationTimeout="250"
    android:description="@string/a11y_desc" />
EOF_ALVOLANTE
# Zonas peligrosas: poligonos oficiales de barrios populares de la Ciudad (solo Capital)
timeout 300 python3 zonas.py || echo 'No se pudieron bajar las zonas'
echo "Proyecto generado"
