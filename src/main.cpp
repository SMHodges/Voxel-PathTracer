// raw Win32 UNICODE-safe entry point, CLI parser, interactive input, and clean teardown

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <windowsx.h>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <string>

#include "app.h"

namespace {

std::atomic<bool> gQuit{ false };

BOOL WINAPI consoleCtrlHandler(DWORD ctrlType) {
    if (ctrlType == CTRL_C_EVENT || ctrlType == CTRL_BREAK_EVENT
        || ctrlType == CTRL_CLOSE_EVENT || ctrlType == CTRL_SHUTDOWN_EVENT) {
        gQuit.store(true);
        PostQuitMessage(0);
        return TRUE;
    }
    return FALSE;
}

struct WindowCtx {
    VoxelApp*   app = nullptr;
    InputState  input{};
    bool        rmbDown = false;
    int         lastMouseX = 0;
    int         lastMouseY = 0;
    uint32_t    pendingW = 0;
    uint32_t    pendingH = 0;
    bool        fullscreen = false;
    WINDOWPLACEMENT savedPlacement{ sizeof(WINDOWPLACEMENT) };
    bool        requestShot = false;
};

void toggleBorderlessFullscreen(HWND hwnd, WindowCtx& ctx) {
    LONG style = GetWindowLongW(hwnd, GWL_STYLE);
    if (!ctx.fullscreen) {
        GetWindowPlacement(hwnd, &ctx.savedPlacement);
        MONITORINFO mi{ sizeof(MONITORINFO) };
        if (GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTOPRIMARY), &mi)) {
            SetWindowLongW(hwnd, GWL_STYLE, style & ~WS_OVERLAPPEDWINDOW);
            SetWindowPos(hwnd, HWND_TOP,
                mi.rcMonitor.left, mi.rcMonitor.top,
                mi.rcMonitor.right - mi.rcMonitor.left,
                mi.rcMonitor.bottom - mi.rcMonitor.top,
                SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
            ctx.fullscreen = true;
        }
    } else {
        SetWindowLongW(hwnd, GWL_STYLE, style | WS_OVERLAPPEDWINDOW);
        SetWindowPlacement(hwnd, &ctx.savedPlacement);
        SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
            SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
        ctx.fullscreen = false;
    }
}

LRESULT CALLBACK wndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    WindowCtx* ctx = reinterpret_cast<WindowCtx*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    switch (msg) {
    case WM_CLOSE:
        // defer DestroyWindow until after swapchain and GPU teardown in main()
        gQuit.store(true);
        return 0;
    case WM_DESTROY:
        gQuit.store(true);
        PostQuitMessage(0);
        return 0;
    case WM_SIZE:
        if (ctx && wp != SIZE_MINIMIZED) {
            ctx->pendingW = LOWORD(lp);
            ctx->pendingH = HIWORD(lp);
        }
        return 0;
    case WM_RBUTTONDOWN:
        if (ctx) {
            ctx->rmbDown = true;
            ctx->lastMouseX = GET_X_LPARAM(lp);
            ctx->lastMouseY = GET_Y_LPARAM(lp);
            SetCapture(hwnd);
        }
        return 0;
    case WM_RBUTTONUP:
        if (ctx) {
            ctx->rmbDown = false;
            ReleaseCapture();
        }
        return 0;
    case WM_LBUTTONDOWN:
        if (ctx) {
            ctx->input.fireHeld = true;
            ctx->input.fireJustPressed = true;
        }
        return 0;
    case WM_LBUTTONUP:
        if (ctx) {
            ctx->input.fireHeld = false;
        }
        return 0;
    case WM_MOUSEMOVE:
        if (ctx) {
            int mx = GET_X_LPARAM(lp);
            int my = GET_Y_LPARAM(lp);
            RECT rc{};
            GetClientRect(hwnd, &rc);
            float rw = static_cast<float>(std::max<LONG>(rc.right - rc.left, 1));
            float rh = static_cast<float>(std::max<LONG>(rc.bottom - rc.top, 1));
            ctx->input.cursorNormX = std::clamp(static_cast<float>(mx) / rw, 0.0f, 1.0f);
            ctx->input.cursorNormY = std::clamp(static_cast<float>(my) / rh, 0.0f, 1.0f);
            if (ctx->rmbDown && ctx->app) {
                ctx->app->camera().onMouseDrag(static_cast<float>(mx - ctx->lastMouseX), static_cast<float>(my - ctx->lastMouseY));
                ctx->lastMouseX = mx;
                ctx->lastMouseY = my;
            }
        }
        return 0;
    case WM_MOUSEWHEEL:
        if (ctx && ctx->app) {
            float steps = static_cast<float>(GET_WHEEL_DELTA_WPARAM(wp)) / static_cast<float>(WHEEL_DELTA);
            ctx->app->camera().onScroll(steps);
        }
        return 0;
    case WM_KEYDOWN:
        if (ctx && ctx->app) {
            bool repeat = (lp & (1 << 30)) != 0;
            if (wp == VK_ESCAPE) {
                gQuit.store(true);
                PostMessageW(hwnd, WM_CLOSE, 0, 0);
                return 0;
            }
            if (!repeat) {
                switch (wp) {
                case '1': ctx->app->setScene(0); break;
                case '2': ctx->app->setScene(1); break;
                case '3': ctx->app->setScene(2); break;
                case 'V': ctx->app->cycleDebugView(); break;
                case 'P': ctx->app->togglePause(); break;
                case 'R': ctx->app->resetScene(); break;
                case 'H': ctx->app->toggleHud(); break;
                case VK_TAB: ctx->app->toggleCameraMode(); break;
                case 'B': ctx->app->setTool(0); break;
                case 'L': ctx->app->setTool(1); break;
                case 'M': ctx->app->setTool(2); break;
                case 'T':
                case VK_OEM_PERIOD: ctx->app->cycleBrushMaterial(1); break;
                case VK_OEM_COMMA:  ctx->app->cycleBrushMaterial(-1); break;
                case VK_OEM_4:      ctx->app->adjustToolRadius(-1.5f); break;
                case VK_OEM_6:      ctx->app->adjustToolRadius(1.5f); break;
                case 'C':
                case VK_F2:         ctx->requestShot = true; break;
                case VK_F11:        toggleBorderlessFullscreen(hwnd, *ctx); break;
                default: break;
                }
            }
            switch (wp) {
            case 'W': ctx->input.moveFwd = true; break;
            case 'S': ctx->input.moveBack = true; break;
            case 'A': ctx->input.moveLeft = true; break;
            case 'D': ctx->input.moveRight = true; break;
            case 'E': case VK_SPACE: ctx->input.moveUp = true; break;
            case 'Q': case VK_CONTROL: ctx->input.moveDown = true; break;
            case VK_SHIFT: ctx->input.fastMove = true; break;
            case VK_LEFT:  case 'J': ctx->input.sunLeft = true; break;
            case VK_RIGHT: case 'U': ctx->input.sunRight = true; break;
            case VK_UP:    ctx->input.sunUp = true; break;
            case VK_DOWN:  ctx->input.sunDown = true; break;
            default: break;
            }
        }
        return 0;
    case WM_KEYUP:
        if (ctx) {
            switch (wp) {
            case 'W': ctx->input.moveFwd = false; break;
            case 'S': ctx->input.moveBack = false; break;
            case 'A': ctx->input.moveLeft = false; break;
            case 'D': ctx->input.moveRight = false; break;
            case 'E': case VK_SPACE: ctx->input.moveUp = false; break;
            case 'Q': case VK_CONTROL: ctx->input.moveDown = false; break;
            case VK_SHIFT: ctx->input.fastMove = false; break;
            case VK_LEFT:  case 'J': ctx->input.sunLeft = false; break;
            case VK_RIGHT: case 'U': ctx->input.sunRight = false; break;
            case VK_UP:    ctx->input.sunUp = false; break;
            case VK_DOWN:  ctx->input.sunDown = false; break;
            default: break;
            }
        }
        return 0;
    default:
        break;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

bool parseArgs(int argc, char** argv, AppConfig& cfg) {
    bool customRes = false;
    for (int i = 1; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--backend" && i + 1 < argc) {
            std::string b = argv[++i];
            if (b == "vk" || b == "vulkan") cfg.backend = BackendType::Vulkan;
            else if (b == "dx12" || b == "d3d12") cfg.backend = BackendType::DX12;
            else {
                std::fprintf(stderr, "unknown backend '%s' (use dx12 or vk)\n", b.c_str());
                return false;
            }
        } else if (a == "--benchmark") {
            uint32_t n = 120u;
            if (i + 1 < argc && argv[i + 1][0] != '-') {
                n = static_cast<uint32_t>(std::max(10, std::atoi(argv[++i])));
            }
            cfg.benchmarkFrames = n;
            cfg.headless = true;
        } else if (a == "--capture") {
            cfg.captureMode = true;
            cfg.headless = true;
        } else if (a == "--width" && i + 1 < argc) {
            cfg.width = static_cast<uint32_t>(std::max(64, std::atoi(argv[++i])));
            customRes = true;
        } else if (a == "--height" && i + 1 < argc) {
            cfg.height = static_cast<uint32_t>(std::max(64, std::atoi(argv[++i])));
            customRes = true;
        } else if (a == "--scene" && i + 1 < argc) {
            int s = std::atoi(argv[++i]);
            cfg.sceneId = static_cast<uint32_t>(std::clamp(s - 1, 0, 2));
        } else if (a == "--shaders" && i + 1 < argc) {
            cfg.shaderRoot = argv[++i];
        } else if (a == "--help" || a == "-h") {
            std::printf("usage: voxel_pt.exe [--backend dx12|vk] [--benchmark N] [--capture] [--width W --height H] [--scene 1-3]\n");
            return false;
        }
    }
    if (cfg.headless && !customRes) {
        cfg.width = 1920;
        cfg.height = 1080;
    }
    return true;
}

std::string makeTimestampedShotPath(const std::string& dir, const char* backend) {
    std::time_t now = std::time(nullptr);
    std::tm tmBuf{};
    localtime_s(&tmBuf, &now);
    char buf[128]{};
    std::snprintf(buf, sizeof(buf), "%s/%s_%04d%02d%02d_%02d%02d%02d.png",
        dir.c_str(), backend,
        tmBuf.tm_year + 1900, tmBuf.tm_mon + 1, tmBuf.tm_mday,
        tmBuf.tm_hour, tmBuf.tm_min, tmBuf.tm_sec);
    return buf;
}

} // namespace

int main(int argc, char** argv) {
    SetConsoleCtrlHandler(consoleCtrlHandler, TRUE);

    AppConfig cfg{};
    if (!parseArgs(argc, argv, cfg)) return 1;

    // headless CLI benchmark or capture modes
    if (cfg.headless) {
        VoxelApp app;
        if (!app.init(cfg, nullptr)) return 1;
        int rc = 0;
        if (cfg.benchmarkFrames > 0u) rc = app.runBenchmark(cfg.benchmarkFrames);
        if (rc == 0 && cfg.captureMode) rc = app.runCapture();
        app.shutdown();
        return rc;
    }

    // interactive windowed mode
    HINSTANCE hInst = GetModuleHandleW(nullptr);
    const wchar_t* kClassName = L"VoxelPathTracerWnd";

    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(WNDCLASSEXW);
    wc.style = CS_HREDRAW | CS_VREDRAW;
    wc.lpfnWndProc = wndProc;
    wc.hInstance = hInst;
    wc.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(32512)); // IDC_ARROW
    wc.lpszClassName = kClassName;
    if (!RegisterClassExW(&wc)) return 1;

    RECT wr{ 0, 0, static_cast<LONG>(cfg.width), static_cast<LONG>(cfg.height) };
    AdjustWindowRect(&wr, WS_OVERLAPPEDWINDOW, FALSE);

    const wchar_t* title = (cfg.backend == BackendType::Vulkan)
        ? L"Voxel Path Tracer [VULKAN]"
        : L"Voxel Path Tracer [DX12]";

    HWND hwnd = CreateWindowExW(
        0, kClassName, title, WS_OVERLAPPEDWINDOW,
        CW_USEDEFAULT, CW_USEDEFAULT,
        wr.right - wr.left, wr.bottom - wr.top,
        nullptr, nullptr, hInst, nullptr);
    if (!hwnd) return 1;

    WindowCtx ctx{};
    SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(&ctx));

    VoxelApp app;
    if (!app.init(cfg, hwnd)) {
        DestroyWindow(hwnd);
        return 1;
    }
    ctx.app = &app;

    ShowWindow(hwnd, SW_SHOW);
    UpdateWindow(hwnd);

    auto prevTime = std::chrono::high_resolution_clock::now();
    MSG msg{};

    while (!gQuit.load()) {
        while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
            if (msg.message == WM_QUIT) {
                gQuit.store(true);
                break;
            }
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        if (gQuit.load()) break;

        if (ctx.pendingW > 0 && ctx.pendingH > 0) {
            app.resize(ctx.pendingW, ctx.pendingH);
            ctx.pendingW = 0;
            ctx.pendingH = 0;
        }

        auto now = std::chrono::high_resolution_clock::now();
        float dt = std::chrono::duration<float>(now - prevTime).count();
        prevTime = now;

        app.tickAndRender(dt, ctx.input, false);
        ctx.input.fireJustPressed = false;

        if (ctx.requestShot) {
            ctx.requestShot = false;
            std::string path = makeTimestampedShotPath(cfg.renderDir,
                cfg.backend == BackendType::Vulkan ? "vk" : "dx12");
            bool ok = app.saveScreenshot(path);
            std::printf("screenshot %s -> %s\n", path.c_str(), ok ? "saved" : "failed");
        }
    }

    app.shutdown();
    if (IsWindow(hwnd)) DestroyWindow(hwnd);
    UnregisterClassW(kClassName, hInst);
    return 0;
}
