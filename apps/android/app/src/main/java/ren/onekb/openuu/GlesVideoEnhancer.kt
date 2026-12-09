package ren.onekb.openuu

import android.graphics.SurfaceTexture
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLSurface
import android.opengl.GLES20
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.view.Surface
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

internal fun shouldEnhanceVideo(
    enabled: Boolean,
    isPopover: Boolean,
    sourceWidth: Int,
    sourceHeight: Int,
    targetWidth: Int,
    targetHeight: Int
): Boolean {
    if (!enabled || isPopover || sourceWidth <= 0 || sourceHeight <= 0 || targetWidth <= 0 || targetHeight <= 0) return false
    if (maxOf(sourceWidth, sourceHeight) > 1280 || sourceWidth * sourceHeight > 1280 * 720) return false
    return targetWidth >= sourceWidth * 1.5f && targetHeight >= sourceHeight * 1.5f
}

internal class GlesVideoEnhancer private constructor(
    private val outputSurface: Surface,
    private val sourceWidth: Int,
    private val sourceHeight: Int,
    private val outputWidth: Int,
    private val outputHeight: Int,
    private val onFailure: (() -> Unit)?
) {
    companion object {
        private const val TAG = "OpenUUGlesEnhancer"
        private const val GL_TEXTURE_EXTERNAL_OES = 0x8D65

        fun create(
            outputSurface: Surface,
            sourceWidth: Int,
            sourceHeight: Int,
            outputWidth: Int,
            outputHeight: Int,
            onFailure: (() -> Unit)?
        ): GlesVideoEnhancer? {
            val enhancer = GlesVideoEnhancer(
                outputSurface,
                sourceWidth,
                sourceHeight,
                outputWidth,
                outputHeight,
                onFailure
            )
            return if (enhancer.ready) enhancer else {
                enhancer.release()
                null
            }
        }
    }

    private val thread = HandlerThread("OpenUUGlesEnhancer").apply { start() }
    private val handler = Handler(thread.looper)
    private val released = AtomicBoolean(false)
    private val failed = AtomicBoolean(false)
    private val framePending = AtomicBoolean(false)
    private val readyLatch = CountDownLatch(1)
    private val transform = FloatArray(16)
    private val positions: FloatBuffer = ByteBuffer
        .allocateDirect(6 * 4)
        .order(ByteOrder.nativeOrder())
        .asFloatBuffer()
        .apply {
            put(floatArrayOf(-1f, -1f, 3f, -1f, -1f, 3f))
            position(0)
        }

    private var eglDisplay: EGLDisplay = EGL14.EGL_NO_DISPLAY
    private var eglContext: EGLContext = EGL14.EGL_NO_CONTEXT
    private var eglOutput: EGLSurface = EGL14.EGL_NO_SURFACE
    private var textureId = 0
    private var program = 0
    private var enhancedTextureId = 0
    private var framebufferId = 0
    private var blitProgram = 0
    private var textureMatrixHandle = -1
    private var sourceSizeHandle = -1
    private var positionHandle = -1
    private var blitPositionHandle = -1
    private var blitTextureHandle = -1
    private var surfaceTexture: SurfaceTexture? = null
    private var inputSurface: Surface? = null
    private var ready = false
    private var slowFrames = 0

    init {
        handler.post {
            ready = initialize()
            readyLatch.countDown()
        }
        readyLatch.await(1500, TimeUnit.MILLISECONDS)
    }

    private fun initialize(): Boolean {
        return try {
            eglDisplay = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
            if (eglDisplay == EGL14.EGL_NO_DISPLAY) return false
            val version = IntArray(2)
            if (!EGL14.eglInitialize(eglDisplay, version, 0, version, 1)) return false
            val attributes = intArrayOf(
                EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
                EGL14.EGL_SURFACE_TYPE, EGL14.EGL_WINDOW_BIT,
                EGL14.EGL_RED_SIZE, 8,
                EGL14.EGL_GREEN_SIZE, 8,
                EGL14.EGL_BLUE_SIZE, 8,
                EGL14.EGL_ALPHA_SIZE, 8,
                EGL14.EGL_NONE
            )
            val configs = arrayOfNulls<EGLConfig>(1)
            val count = IntArray(1)
            if (!EGL14.eglChooseConfig(eglDisplay, attributes, 0, configs, 0, 1, count, 0) || count[0] == 0) {
                return false
            }
            val config = configs[0] ?: return false
            eglContext = EGL14.eglCreateContext(
                eglDisplay,
                config,
                EGL14.EGL_NO_CONTEXT,
                intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE),
                0
            )
            if (eglContext == EGL14.EGL_NO_CONTEXT) return false
            eglOutput = EGL14.eglCreateWindowSurface(
                eglDisplay,
                config,
                outputSurface,
                intArrayOf(EGL14.EGL_NONE),
                0
            )
            if (eglOutput == EGL14.EGL_NO_SURFACE) return false
            if (!EGL14.eglMakeCurrent(eglDisplay, eglOutput, eglOutput, eglContext)) return false

            textureId = createExternalTexture()
            program = createProgram(ShaderSource.VERTEX_SHADER, ShaderSource.FRAGMENT_SHADER)
            if (program == 0) return false
            textureMatrixHandle = GLES20.glGetUniformLocation(program, "uTexMatrix")
            sourceSizeHandle = GLES20.glGetUniformLocation(program, "uSourceSize")
            positionHandle = GLES20.glGetAttribLocation(program, "aPosition")
            if (textureMatrixHandle < 0 || sourceSizeHandle < 0 || positionHandle < 0) return false
            blitProgram = createProgram(ShaderSource.VERTEX_SHADER, ShaderSource.BLIT_FRAGMENT_SHADER)
            if (blitProgram == 0) return false
            blitPositionHandle = GLES20.glGetAttribLocation(blitProgram, "aPosition")
            blitTextureHandle = GLES20.glGetUniformLocation(blitProgram, "uTexture")
            if (blitPositionHandle < 0 || blitTextureHandle < 0) return false
            if (!createIntermediateTarget()) return false

            val texture = SurfaceTexture(textureId)
            texture.setDefaultBufferSize(sourceWidth, sourceHeight)
            texture.setOnFrameAvailableListener({ scheduleFrame() }, handler)
            surfaceTexture = texture
            inputSurface = Surface(texture)
            GLES20.glViewport(0, 0, outputWidth, outputHeight)
            GLES20.glClearColor(0f, 0f, 0f, 1f)
            Log.i(TAG, "enabled ${sourceWidth}x$sourceHeight -> ${outputWidth}x$outputHeight")
            true
        } catch (error: Throwable) {
            Log.w(TAG, "EGL/GL initialization failed", error)
            false
        }
    }

    private fun createExternalTexture(): Int {
        val texture = IntArray(1)
        GLES20.glGenTextures(1, texture, 0)
        if (texture[0] == 0) return 0
        GLES20.glBindTexture(GL_TEXTURE_EXTERNAL_OES, texture[0])
        GLES20.glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
        GLES20.glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
        return texture[0]
    }

    private fun createProgram(vertexSource: String, fragmentSource: String): Int {
        val vertex = compileShader(GLES20.GL_VERTEX_SHADER, vertexSource)
        val fragment = compileShader(GLES20.GL_FRAGMENT_SHADER, fragmentSource)
        if (vertex == 0 || fragment == 0) return 0
        val result = GLES20.glCreateProgram()
        if (result == 0) return 0
        GLES20.glAttachShader(result, vertex)
        GLES20.glAttachShader(result, fragment)
        GLES20.glLinkProgram(result)
        val status = IntArray(1)
        GLES20.glGetProgramiv(result, GLES20.GL_LINK_STATUS, status, 0)
        GLES20.glDeleteShader(vertex)
        GLES20.glDeleteShader(fragment)
        if (status[0] == 0) {
            Log.e(TAG, "program link failed: ${GLES20.glGetProgramInfoLog(result)}")
            GLES20.glDeleteProgram(result)
            return 0
        }
        return result
    }

    private fun createIntermediateTarget(): Boolean {
        val width = sourceWidth * 2
        val height = sourceHeight * 2
        val texture = IntArray(1)
        GLES20.glGenTextures(1, texture, 0)
        if (texture[0] == 0) return false
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, texture[0])
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
        GLES20.glTexImage2D(
            GLES20.GL_TEXTURE_2D,
            0,
            GLES20.GL_RGBA,
            width,
            height,
            0,
            GLES20.GL_RGBA,
            GLES20.GL_UNSIGNED_BYTE,
            null
        )
        val framebuffer = IntArray(1)
        GLES20.glGenFramebuffers(1, framebuffer, 0)
        if (framebuffer[0] == 0) {
            GLES20.glDeleteTextures(1, texture, 0)
            return false
        }
        GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, framebuffer[0])
        GLES20.glFramebufferTexture2D(
            GLES20.GL_FRAMEBUFFER,
            GLES20.GL_COLOR_ATTACHMENT0,
            GLES20.GL_TEXTURE_2D,
            texture[0],
            0
        )
        val status = GLES20.glCheckFramebufferStatus(GLES20.GL_FRAMEBUFFER)
        GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, 0)
        if (status != GLES20.GL_FRAMEBUFFER_COMPLETE) {
            GLES20.glDeleteFramebuffers(1, framebuffer, 0)
            GLES20.glDeleteTextures(1, texture, 0)
            return false
        }
        enhancedTextureId = texture[0]
        framebufferId = framebuffer[0]
        return true
    }

    private fun compileShader(type: Int, source: String): Int {
        val shader = GLES20.glCreateShader(type)
        if (shader == 0) return 0
        GLES20.glShaderSource(shader, source)
        GLES20.glCompileShader(shader)
        val status = IntArray(1)
        GLES20.glGetShaderiv(shader, GLES20.GL_COMPILE_STATUS, status, 0)
        if (status[0] == 0) {
            Log.e(TAG, "shader compile failed: ${GLES20.glGetShaderInfoLog(shader)}")
            GLES20.glDeleteShader(shader)
            return 0
        }
        return shader
    }

    fun getInputSurface(): Surface? = inputSurface

    private fun scheduleFrame() {
        if (released.get() || failed.get()) return
        if (!framePending.compareAndSet(false, true)) return
        handler.post {
            framePending.set(false)
            renderFrame()
        }
    }

    private fun renderFrame() {
        if (released.get() || failed.get()) return
        try {
            if (!EGL14.eglMakeCurrent(eglDisplay, eglOutput, eglOutput, eglContext)) {
                throw IllegalStateException("eglMakeCurrent failed")
            }
            val texture = surfaceTexture ?: return
            val startedNs = System.nanoTime()
            texture.updateTexImage()
            texture.getTransformMatrix(transform)

            GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, framebufferId)
            GLES20.glViewport(0, 0, sourceWidth * 2, sourceHeight * 2)
            GLES20.glUseProgram(program)
            GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
            GLES20.glBindTexture(GL_TEXTURE_EXTERNAL_OES, textureId)
            GLES20.glUniformMatrix4fv(textureMatrixHandle, 1, false, transform, 0)
            GLES20.glUniform2f(sourceSizeHandle, sourceWidth.toFloat(), sourceHeight.toFloat())
            GLES20.glEnableVertexAttribArray(positionHandle)
            GLES20.glVertexAttribPointer(positionHandle, 2, GLES20.GL_FLOAT, false, 0, positions)
            GLES20.glDrawArrays(GLES20.GL_TRIANGLES, 0, 3)
            GLES20.glDisableVertexAttribArray(positionHandle)

            GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, 0)
            GLES20.glViewport(0, 0, outputWidth, outputHeight)
            GLES20.glUseProgram(blitProgram)
            GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
            GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, enhancedTextureId)
            GLES20.glUniform1i(blitTextureHandle, 0)
            GLES20.glEnableVertexAttribArray(blitPositionHandle)
            GLES20.glVertexAttribPointer(blitPositionHandle, 2, GLES20.GL_FLOAT, false, 0, positions)
            GLES20.glDrawArrays(GLES20.GL_TRIANGLES, 0, 3)
            GLES20.glDisableVertexAttribArray(blitPositionHandle)
            if (!EGL14.eglSwapBuffers(eglDisplay, eglOutput)) {
                throw IllegalStateException("eglSwapBuffers failed")
            }
            val elapsedMs = (System.nanoTime() - startedNs) / 1_000_000L
            if (elapsedMs > 40L) {
                slowFrames++
                if (slowFrames >= 6) throw IllegalStateException("GPU overloaded (${elapsedMs}ms/frame)")
            } else if (slowFrames > 0) {
                slowFrames--
            }
        } catch (error: Throwable) {
            fail(error)
        }
    }

    private fun fail(error: Throwable) {
        if (!failed.compareAndSet(false, true)) return
        Log.w(TAG, "enhancement failed; falling back to direct video", error)
        onFailure?.invoke()
    }

    fun release() {
        if (!released.compareAndSet(false, true)) return
        handler.post {
            runCatching { surfaceTexture?.setOnFrameAvailableListener(null) }
            runCatching { surfaceTexture?.release() }
            runCatching { inputSurface?.release() }
            surfaceTexture = null
            inputSurface = null
            if (eglDisplay != EGL14.EGL_NO_DISPLAY && eglContext != EGL14.EGL_NO_CONTEXT) {
                runCatching { EGL14.eglMakeCurrent(eglDisplay, eglOutput, eglOutput, eglContext) }
            }
            if (textureId != 0) runCatching { GLES20.glDeleteTextures(1, intArrayOf(textureId), 0) }
            if (program != 0) runCatching { GLES20.glDeleteProgram(program) }
            if (enhancedTextureId != 0) runCatching { GLES20.glDeleteTextures(1, intArrayOf(enhancedTextureId), 0) }
            if (framebufferId != 0) runCatching { GLES20.glDeleteFramebuffers(1, intArrayOf(framebufferId), 0) }
            if (blitProgram != 0) runCatching { GLES20.glDeleteProgram(blitProgram) }
            if (eglDisplay != EGL14.EGL_NO_DISPLAY) {
                runCatching { EGL14.eglMakeCurrent(eglDisplay, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT) }
                if (eglOutput != EGL14.EGL_NO_SURFACE) runCatching { EGL14.eglDestroySurface(eglDisplay, eglOutput) }
                if (eglContext != EGL14.EGL_NO_CONTEXT) runCatching { EGL14.eglDestroyContext(eglDisplay, eglContext) }
                runCatching { EGL14.eglTerminate(eglDisplay) }
            }
            eglOutput = EGL14.EGL_NO_SURFACE
            eglContext = EGL14.EGL_NO_CONTEXT
            eglDisplay = EGL14.EGL_NO_DISPLAY
            thread.quitSafely()
        }
    }

    private object ShaderSource {
        const val VERTEX_SHADER = """
            attribute vec2 aPosition;
            varying vec2 vUv;
            void main() {
                vUv = aPosition * 0.5 + 0.5;
                gl_Position = vec4(aPosition, 0.0, 1.0);
            }
        """

        const val FRAGMENT_SHADER = """
            #extension GL_OES_EGL_image_external : require
            precision highp float;
            precision highp int;
            uniform samplerExternalOES uTexture;
            uniform mat4 uTexMatrix;
            uniform vec2 uSourceSize;
            varying vec2 vUv;
            const vec3 luma = vec3(0.2126, 0.7152, 0.0722);

            vec4 sampleSource(vec2 pixel) {
                vec2 clamped = clamp(pixel, vec2(0.0), uSourceSize - 1.0);
                vec2 uv = (uTexMatrix * vec4(clamped / uSourceSize, 0.0, 1.0)).xy;
                return texture2D(uTexture, uv);
            }

            float sampleLuma(vec2 pixel) {
                return dot(sampleSource(pixel).rgb, luma);
            }

            void main() {
                vec2 pixel = vec2(gl_FragCoord.x, uSourceSize.y * 2.0 - gl_FragCoord.y);
                vec2 center = floor(pixel * 0.5);
                float t0 = sampleLuma(center + vec2(-1.0, -1.0));
                float t1 = sampleLuma(center + vec2(0.0, -1.0));
                float t2 = sampleLuma(center + vec2(1.0, -1.0));
                float t3 = sampleLuma(center + vec2(-1.0, 0.0));
                float t4 = sampleLuma(center);
                float t5 = sampleLuma(center + vec2(1.0, 0.0));
                float t6 = sampleLuma(center + vec2(-1.0, 1.0));
                float t7 = sampleLuma(center + vec2(0.0, 1.0));
                float t8 = sampleLuma(center + vec2(1.0, 1.0));
                float low = min(min(min(t0, t1), min(t2, t3)), min(min(t4, t5), min(min(t6, t7), t8)));
                float high = max(max(max(t0, t1), max(t2, t3)), max(max(t4, t5), max(max(t6, t7), t8)));
                vec4 first = vec4(t0, t1, t2, t3) - 0.5;
                vec4 second = vec4(t4, t5, t6, t7) - 0.5;
                float last = t8 - 0.5;
                float u0 = max(0.0, dot(vec4(0.58454, 0.836428, 0.205333, -0.174306), first) + dot(vec4(-0.30781, -0.217893, 0.054583, 0.002249), second) + 0.068949 * last - 0.565783);
                float u1 = max(0.0, dot(vec4(-0.0996, -0.055069, -0.251048, 0.406139), first) + dot(vec4(0.87917, -0.214716, -0.036879, 0.20062), second) + 0.048418 * last + 0.248115);
                float u2 = max(0.0, dot(vec4(-0.122558, 0.003367, -0.142407, -0.153275), first) + dot(vec4(0.984098, 0.298049, -0.08423, 0.06168), second) - 0.076572 * last + 0.224101);
                float u3 = max(0.0, dot(vec4(-0.099349, 0.242241, -0.126607, 0.159809), first) + dot(vec4(0.866165, 0.049943, -0.077032, -0.246658), second) - 0.137204 * last + 0.195172);
                float u4 = max(0.0, dot(vec4(-0.005917, 0.056769, 0.246899, -0.11739), first) + dot(vec4(-0.716837, 0.202665, 0.298884, 0.117684), second) + 0.769276 * last - 0.382302);
                float u5 = max(0.0, dot(vec4(0.140419, 0.131591, -0.065758, -0.016726), first) + dot(vec4(-0.767218, 0.174517, -0.161544, -0.034381), second) + 0.103677 * last + 0.176046);
                float u6 = max(0.0, dot(vec4(0.066775, -0.264402, 0.286113, -0.122879), first) + dot(vec4(0.566068, -0.155067, -0.392822, -0.236455), second) - 0.136424 * last + 0.154065);
                float u7 = max(0.0, dot(vec4(0.030642, -0.258951, -0.100857, -0.248553), first) + dot(vec4(0.555185, -0.285366, 0.017998, -0.210973), second) + 0.083696 * last + 0.256628);
                vec4 hiddenFirst = vec4(u0, u1, u2, u3);
                vec4 hiddenSecond = vec4(u4, u5, u6, u7);
                int phase = int(mod(floor(pixel.y), 2.0)) * 2 + int(mod(floor(pixel.x), 2.0));
                float residual = 0.0;
                if (phase == 0) residual = dot(vec4(1.162782, -0.038564, -0.235183, 0.479058), hiddenFirst) + dot(vec4(-0.519953, -0.105814, 0.000314, 0.372558), hiddenSecond) - 0.108877;
                else if (phase == 1) residual = dot(vec4(1.083706, -0.41075, 0.279796, 0.32112), hiddenFirst) + dot(vec4(-0.087849, -0.101787, -0.1114, 0.414069), hiddenSecond) - 0.096155;
                else if (phase == 2) residual = dot(vec4(-1.27159, 0.275973, -0.172302, -0.165631), hiddenFirst) + dot(vec4(-0.157134, -0.377732, 0.312608, 0.123456), hiddenSecond) - 0.007134;
                else residual = dot(vec4(-1.289305, -0.034652, 0.414822, -0.293472), hiddenFirst) + dot(vec4(0.296134, -0.176617, 0.153194, 0.270252), hiddenSecond) - 0.087249;
                vec3 baseline = sampleSource(pixel * 0.5).rgb;
                float brightness = dot(baseline, luma);
                float delta = clamp(brightness + clamp(residual, -0.16, 0.16), low, high) - brightness;
                gl_FragColor = vec4(clamp(baseline + delta, 0.0, 1.0), 1.0);
            }
        """

        const val BLIT_FRAGMENT_SHADER = """
            precision mediump float;
            uniform sampler2D uTexture;
            varying vec2 vUv;
            void main() {
                gl_FragColor = texture2D(uTexture, vUv);
            }
        """
    }
}
