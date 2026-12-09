#include "vlc_player_plugin.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <flutter/event_channel.h>
#include <flutter/event_sink.h>
#include <flutter/event_stream_handler_functions.h>
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>
#include <flutter/texture_registrar.h>
#include <flutter_messenger.h>
#include <flutter_plugin_registrar.h>

#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <functional>
#include <future>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "vlc_player_core.h"

namespace vlc_player {
namespace {

using EncodableList = flutter::EncodableList;
using EncodableMap = flutter::EncodableMap;
using EncodableValue = flutter::EncodableValue;

std::wstring ExecutableDirectory() {
  std::wstring path(MAX_PATH, L'\0');
  while (true) {
    const DWORD length = GetModuleFileNameW(
        nullptr, path.data(), static_cast<DWORD>(path.size()));
    if (length == 0) {
      return L"";
    }
    if (static_cast<size_t>(length) < path.size()) {
      path.resize(length);
      break;
    }
    path.resize(path.size() * 2);
  }

  const size_t separator = path.find_last_of(L"\\/");
  return separator == std::wstring::npos ? L"" : path.substr(0, separator);
}

bool FileExists(const std::wstring &path) {
  const DWORD attributes = GetFileAttributesW(path.c_str());
  return attributes != INVALID_FILE_ATTRIBUTES &&
         (attributes & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

bool DirectoryExists(const std::wstring &path) {
  const DWORD attributes = GetFileAttributesW(path.c_str());
  return attributes != INVALID_FILE_ATTRIBUTES &&
         (attributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

bool ConfigureVlcRuntime(std::string *error) {
  const std::wstring app_directory = ExecutableDirectory();
  if (app_directory.empty()) {
    *error = "Unable to locate the Windows app directory.";
    return false;
  }

  const std::wstring bundled_libvlc = app_directory + L"\\libvlc.dll";
  const std::wstring bundled_libvlccore = app_directory + L"\\libvlccore.dll";
  const std::wstring plugins_directory = app_directory + L"\\plugins";
  if (!FileExists(bundled_libvlc) || !FileExists(bundled_libvlccore) ||
      !DirectoryExists(plugins_directory)) {
    *error =
        "The VLC Windows runtime is missing from the app bundle. Rebuild the "
        "Windows app so the plugin can download and bundle VLC.";
    return false;
  }

  SetEnvironmentVariableW(L"VLC_PLUGIN_PATH", plugins_directory.c_str());
  return true;
}

const EncodableValue *FindValue(const EncodableMap &map, const char *key) {
  auto it = map.find(EncodableValue(key));
  return it == map.end() ? nullptr : &it->second;
}

bool ReadInt64(const EncodableMap &map, const char *key, int64_t *value) {
  const EncodableValue *raw = FindValue(map, key);
  if (raw == nullptr) {
    return false;
  }
  if (const auto int_value = std::get_if<int32_t>(raw)) {
    *value = *int_value;
    return true;
  }
  if (const auto long_value = std::get_if<int64_t>(raw)) {
    *value = *long_value;
    return true;
  }
  return false;
}

bool ReadDouble(const EncodableMap &map, const char *key, double *value) {
  const EncodableValue *raw = FindValue(map, key);
  if (raw == nullptr) {
    return false;
  }
  if (const auto double_value = std::get_if<double>(raw)) {
    *value = *double_value;
    return true;
  }
  if (const auto int_value = std::get_if<int32_t>(raw)) {
    *value = *int_value;
    return true;
  }
  if (const auto long_value = std::get_if<int64_t>(raw)) {
    *value = static_cast<double>(*long_value);
    return true;
  }
  return false;
}

std::string ReadString(const EncodableMap &map, const char *key) {
  const EncodableValue *raw = FindValue(map, key);
  if (raw == nullptr) {
    return "";
  }
  if (const auto string_value = std::get_if<std::string>(raw)) {
    return *string_value;
  }
  return "";
}

bool ReadBool(const EncodableMap &map, const char *key) {
  const EncodableValue *raw = FindValue(map, key);
  if (raw == nullptr) {
    return false;
  }
  if (const auto bool_value = std::get_if<bool>(raw)) {
    return *bool_value;
  }
  return false;
}

std::vector<std::string> ReadStringList(const EncodableMap &map,
                                        const char *key) {
  std::vector<std::string> values;
  const EncodableValue *raw = FindValue(map, key);
  const auto list = raw == nullptr ? nullptr : std::get_if<EncodableList>(raw);
  if (list == nullptr) {
    return values;
  }
  for (const auto &item : *list) {
    if (const auto string_value = std::get_if<std::string>(&item)) {
      values.push_back(*string_value);
    }
  }
  return values;
}

std::vector<std::string> ReadHeaders(const EncodableMap &map) {
  std::vector<std::string> headers;
  const EncodableValue *raw = FindValue(map, "httpHeaders");
  const auto header_map =
      raw == nullptr ? nullptr : std::get_if<EncodableMap>(raw);
  if (header_map == nullptr) {
    return headers;
  }

  for (const auto &entry : *header_map) {
    const auto name = std::get_if<std::string>(&entry.first);
    const auto value = std::get_if<std::string>(&entry.second);
    if (name == nullptr || value == nullptr || name->empty() ||
        name->find('\r') != std::string::npos ||
        name->find('\n') != std::string::npos ||
        value->find('\r') != std::string::npos ||
        value->find('\n') != std::string::npos) {
      continue;
    }
    headers.push_back(":http-header=" + *name + ": " + *value);
  }
  return headers;
}

EncodableValue NullableString(const std::string &value) {
  return value.empty() ? EncodableValue() : EncodableValue(value);
}

EncodableList TrackDescriptions(
    const std::vector<VlcTrackDescription> &tracks) {
  EncodableList result;
  for (const auto &track : tracks) {
    EncodableMap item;
    item[EncodableValue("id")] = EncodableValue(track.id);
    item[EncodableValue("name")] = EncodableValue(track.name);
    item[EncodableValue("language")] = NullableString(track.language);
    result.push_back(EncodableValue(item));
  }
  return result;
}

EncodableValue MediaTrackInfo(const VlcMediaTrackInfo &track) {
  EncodableMap info;
  info[EncodableValue("type")] = EncodableValue(track.type);
  info[EncodableValue("codec")] = NullableString(track.codec);
  info[EncodableValue("language")] = NullableString(track.language);
  info[EncodableValue("bitrate")] = EncodableValue(track.bitrate);
  if (track.width > 0) {
    info[EncodableValue("width")] = EncodableValue(track.width);
  }
  if (track.height > 0) {
    info[EncodableValue("height")] = EncodableValue(track.height);
  }
  if (track.channels > 0) {
    info[EncodableValue("channels")] = EncodableValue(track.channels);
  }
  if (track.sample_rate > 0) {
    info[EncodableValue("sampleRate")] = EncodableValue(track.sample_rate);
  }
  return EncodableValue(info);
}

EncodableList MediaTracks(const std::vector<VlcMediaTrackInfo> &tracks) {
  EncodableList result;
  for (const auto &track : tracks) {
    result.push_back(MediaTrackInfo(track));
  }
  return result;
}

EncodableMap MediaInfo(const VlcMediaInfo &info) {
  EncodableMap result;
  result[EncodableValue("title")] = NullableString(info.title);
  result[EncodableValue("artist")] = NullableString(info.artist);
  result[EncodableValue("album")] = NullableString(info.album);
  result[EncodableValue("duration")] = EncodableValue(info.duration);
  result[EncodableValue("videoTracks")] =
      EncodableValue(MediaTracks(info.video_tracks));
  result[EncodableValue("audioTracks")] =
      EncodableValue(MediaTracks(info.audio_tracks));
  result[EncodableValue("subtitleTracks")] =
      EncodableValue(MediaTracks(info.subtitle_tracks));
  return result;
}

EncodableMap MediaStats(const VlcMediaStats &stats) {
  EncodableMap result;
  result[EncodableValue("available")] = EncodableValue(stats.available);
  result[EncodableValue("readBytes")] = EncodableValue(stats.read_bytes);
  result[EncodableValue("inputBitrate")] = EncodableValue(stats.input_bitrate);
  result[EncodableValue("demuxReadBytes")] =
      EncodableValue(stats.demux_read_bytes);
  result[EncodableValue("demuxBitrate")] = EncodableValue(stats.demux_bitrate);
  result[EncodableValue("demuxCorrupted")] =
      EncodableValue(stats.demux_corrupted);
  result[EncodableValue("demuxDiscontinuity")] =
      EncodableValue(stats.demux_discontinuity);
  result[EncodableValue("decodedVideo")] = EncodableValue(stats.decoded_video);
  result[EncodableValue("decodedAudio")] = EncodableValue(stats.decoded_audio);
  result[EncodableValue("displayedPictures")] =
      EncodableValue(stats.displayed_pictures);
  result[EncodableValue("lostPictures")] = EncodableValue(stats.lost_pictures);
  result[EncodableValue("playedAudioBuffers")] =
      EncodableValue(stats.played_audio_buffers);
  result[EncodableValue("lostAudioBuffers")] =
      EncodableValue(stats.lost_audio_buffers);
  result[EncodableValue("sentPackets")] = EncodableValue(stats.sent_packets);
  result[EncodableValue("sentBytes")] = EncodableValue(stats.sent_bytes);
  result[EncodableValue("sendBitrate")] = EncodableValue(stats.send_bitrate);
  return result;
}

}  // namespace

/// 🔴🔴🔴 2026-11-21：**core 的跨线程持有器**。
///
/// 【为什么需要】
/// libvlc 实例（`VLC::Instance` + `VLC::MediaPlayer`）的创建会加载并扫描
/// libvlc 插件，真机实测可阻塞数秒；而 Windows 的 Flutter 平台线程与
/// **Dart UI isolate 共用同一个线程**（Great Thread Merge）⇒ 在平台线程上
/// 创建 core 会连带冻结整个 UI isolate。
///
/// 而本工程的**本地代理 HttpServer 也跑在主 isolate 上** ⇒ UI 一冻结，
/// 播放器连 playlist.m3u8 / enc.key / 分片都取不到 ⇒ 表现为「起播卡死」。
///
/// 【做法】
/// core 改由后台工作线程创建，创建结果放进这个 holder（跨线程用 mutex 保护）；
/// 平台线程只负责投递任务、立即返回。
struct VlcCoreHolder {
  std::mutex mutex;
  std::shared_ptr<VlcPlayerCore> core;
  /// 初始化失败原因（core 创建失败）⇒ 只能通过事件通道回报。
  std::string init_error;
  /// 操作级错误（setSource / seek / 变速等）⇒ 回报一次即可，不影响状态上报。
  std::string op_error;
};

/// 🔴 2026-11-21：**纹理可用回调的令牌**。
///
/// libvlc 的视频回调在**解码线程**上触发，而播放器对象可能已经被销毁
/// ⇒ 回调不能捕获 `this`。改为捕获这个 shared_ptr 令牌：
/// 令牌存活期间回调安全；播放器销毁时置 `disposed`，回调即成为空操作。
struct VlcFrameToken {
  std::atomic<bool> disposed{false};
  std::atomic<int64_t> texture_id{-1};
  flutter::TextureRegistrar *registrar = nullptr;
};

class WindowsVlcPlayer {
 public:
  WindowsVlcPlayer(int64_t view_id, flutter::BinaryMessenger *messenger,
                   flutter::TextureRegistrar *texture_registrar,
                   FlutterDesktopMessengerRef messenger_ref,
                   const std::vector<std::string> &options)
      : texture_registrar_(texture_registrar),
        messenger_ref_(messenger_ref),
        event_channel_(messenger, "vlc_player/events/" + std::to_string(view_id),
                       &flutter::StandardMethodCodec::GetInstance()) {
    auto stream_handler =
        std::make_unique<flutter::StreamHandlerFunctions<EncodableValue>>(
            [this](const EncodableValue *arguments,
                   std::unique_ptr<flutter::EventSink<EncodableValue>> &&events)
                -> std::unique_ptr<
                    flutter::StreamHandlerError<EncodableValue>> {
              {
                std::lock_guard<std::mutex> lock(event_mutex_);
                event_sink_ = std::move(events);
              }
              SendSnapshot(false, true);
              return nullptr;
            },
            [this](const EncodableValue *arguments)
                -> std::unique_ptr<
                    flutter::StreamHandlerError<EncodableValue>> {
              std::lock_guard<std::mutex> lock(event_mutex_);
              event_sink_.reset();
              return nullptr;
            });
    event_channel_.SetStreamHandler(std::move(stream_handler));

    // 🔴 2026-11-21：纹理令牌登记（libvlc 回调在解码线程触发，不能捕获 this）。
    token_->registrar = texture_registrar_;

    // 🔴🔴🔴 2026-11-21：**libvlc 实例/播放器的创建移出平台线程**。
    //
    //   【为什么必须移】
    //   Windows 的 Flutter 平台线程（platform task runner）与 **Dart UI isolate
    //   共用同一个线程**（Great Thread Merge）。而 `VLC::Instance` 的创建会
    //   加载并扫描 libvlc 插件，真机实测可阻塞**数秒**。
    //   之前它在平台线程的 'create' 方法里同步完成 ⇒ 起播时：
    //     · Dart UI isolate 冻结（心跳 HB-UI 报「延迟=6256ms」）；
    //     · **本地代理的 HttpServer 也在主 isolate 上** ⇒ 播放器连
    //       playlist.m3u8 / enc.key / 分片都取不到 ⇒ 表现为「起播卡死」。
    //
    //   【改法】
    //   core 的创建作为后台任务队列的**第一个任务**（FIFO ⇒ 后续 setSource
    //   一定在 core 就绪之后执行），平台线程立即返回，不阻塞。
    StartWorker();

    {
      auto holder = holder_;
      auto token = token_;
      PostTask([holder, token, options]() {
        try {
          auto core = std::make_shared<VlcPlayerCore>(options, [token]() {
            if (!token->disposed.load() && token->texture_id.load() != -1) {
              token->registrar->MarkTextureFrameAvailable(token->texture_id.load());
            }
          });
          std::lock_guard<std::mutex> lock(holder->mutex);
          holder->core = core;
          if (!core->is_valid()) {
            holder->init_error = core->error();
          }
        } catch (const std::exception &error) {
          std::lock_guard<std::mutex> lock(holder->mutex);
          holder->init_error = error.what();
        }
      });
    }

    texture_ = std::make_unique<flutter::TextureVariant>(
        flutter::PixelBufferTexture([this](size_t width, size_t height) {
          return CopyPixelBuffer(width, height);
        }));
    texture_id_ = texture_registrar_->RegisterTexture(texture_.get());
    token_->texture_id.store(texture_id_);
    polling_ = true;
    polling_thread_ = std::thread([this] {
      std::unique_lock<std::mutex> lock(polling_mutex_);
      while (polling_.load()) {
        // 🔴 2026-11-21：改用条件变量等待，Dispose 时能立即唤醒，
        //   不必白等最多 500ms（避免占用平台线程）。
        if (polling_cv_.wait_for(lock, std::chrono::milliseconds(500),
                                 [this] { return !polling_.load(); })) {
          break;
        }
        lock.unlock();
        SendSnapshot(true);
        lock.lock();
      }
    });
  }

  ~WindowsVlcPlayer() { Dispose(); }

  // 🔴 2026-11-21：core 现在是**后台线程异步创建**的，
  //   所以 create 返回时 core 可能还不存在 ⇒ is_valid 不能再依赖 core，
  //   只校验纹理注册是否成功（纹理是在构造里同步注册的）。
  bool is_valid() const { return texture_id_ != -1; }
  std::string error() const {
    std::lock_guard<std::mutex> lock(holder_->mutex);
    return holder_->init_error;
  }
  int64_t texture_id() const { return texture_id_; }

  std::string SetSource(const std::string &uri,
                        const std::vector<std::string> &headers,
                        const std::vector<std::string> &media_options,
                        int64_t start_position,
                        bool auto_play) {
    // 🔴🔴🔴 2026-11-21：**setSource 完全异步化，平台线程不再等待**。
    //
    //   【为什么必须改】
    //   旧实现在平台线程上 `future.wait_for(2 秒)` 等后台线程的结果 ⇒
    //   平台线程被阻塞 2 秒 ⇒（Great Thread Merge）Dart UI isolate 停摆 2 秒
    //   ⇒ **本地代理的 HttpServer（在主 isolate 上）无法应答** ⇒
    //   播放器的 playlist.m3u8 / enc.key / 分片请求全部排队 ⇒ 起播卡死。
    //
    //   【现在的做法】
    //   · 空 URI 仍然同步返回错误（Dart 依赖这个错误码）；
    //   · 其余全部投递到后台队列，**平台线程立即返回**；
    //   · FIFO 队列保证 core 创建 → setSource → play 的顺序不变；
    //   · 真正的失败通过事件通道的 errorDescription 回报给 Dart。
    if (uri.empty()) {
      return "A non-empty uri is required.";
    }
    auto holder = holder_;
    auto access_lock = core_access_mutex_;
    PostTask([holder, access_lock, uri, headers, media_options, start_position,
              auto_play]() mutable {
      std::shared_ptr<VlcPlayerCore> core;
      {
        std::lock_guard<std::mutex> lock(holder->mutex);
        core = holder->core;
      }
      if (core == nullptr) {
        std::lock_guard<std::mutex> lock(holder->mutex);
        if (holder->init_error.empty() && holder->op_error.empty()) {
          holder->op_error = "The VLC player is not ready.";
        }
        return;
      }
      std::string error;
      {
        std::lock_guard<std::mutex> lock(*access_lock);
        error = core->SetSource(uri, headers, media_options, start_position,
                                auto_play);
      }
      if (!error.empty()) {
        std::lock_guard<std::mutex> lock(holder->mutex);
        holder->op_error = error;
      }
    });
    return "";
  }

  std::string Play() {
    // 🔴 2026-11-21：play 也走后台队列（libvlc 的 play 可能等待 input 线程）。
    PostCoreTask([](VlcPlayerCore &core) { return core.Play(); });
    return "";
  }

  /// 🔴🔴🔴 2026-11-21：**pause / stop 改为「投递到后台线程，立即返回」**。
  ///
  /// 【为什么必须改】
  /// Windows 的 Flutter 平台线程（Windows embedder 的 platform task runner）
  /// 与 **Dart UI isolate 共用同一个线程**（Flutter 3.29+ 的
  /// 「Great Thread Merge」）。而 libvlc 的 `player_->pause()` / `player_->stop()`
  /// 是**阻塞调用**：它会等待 libvlc 内部的 input / vout 线程退出，
  /// 期间该线程上的 Dart 事件循环**完全停摆** ⇒
  ///   · Dart 侧的 `Future.timeout` 也救不了（定时器同样不跑）；
  ///   · 界面无响应、心跳停止、看起来像「软件彻底卡死」。
  /// 真机日志（2026-11-21 11:27:09）证实：切到 mpv 时最后一条日志停在
  /// `setValue key=flutter.lunatv_playrecords`，随后 **HB-UI 主 isolate 心跳
  /// 彻底停止**，直到用户重启进程才恢复 —— 这正是 pause 卡在平台线程上的表现。
  ///
  /// 【改法】
  /// 把 libvlc 的阻塞调用放到**专属后台线程**的 FIFO 队列里执行，
  /// 平台线程只负责「入队 + 立刻返回」。
  ///   · 顺序仍被保证：pause → stop → dispose 在同一条队列上按序执行；
  ///   · 纹理回调（CopyPixelBuffer，raster 线程）与状态轮询（polling 线程）
  ///     仍可并发访问 core（core 内部自带 video_mutex_ / state_mutex_）；
  ///   · core 改用 shared_ptr 持有 ⇒ 销毁与后台任务之间不会 use-after-free。
  std::string Pause() {
    if (disposed_.load()) {
      return "";
    }
    PostCoreTask([](VlcPlayerCore &core) { return core.Pause(); });
    return "";
  }

  std::string Stop() {
    if (disposed_.load()) {
      return "";
    }
    PostCoreTask([](VlcPlayerCore &core) { return core.Stop(); });
    return "";
  }

  std::string SeekTo(int64_t milliseconds) {
    // 🔴 2026-11-21：seek 也走后台队列（libvlc 的 setTime 会等输入线程）。
    PostCoreTask([milliseconds](VlcPlayerCore &core) {
      return core.SeekTo(milliseconds);
    });
    return "";
  }

  std::string SetVolume(int volume) {
    PostCoreTask([volume](VlcPlayerCore &core) { return core.SetVolume(volume); });
    return "";
  }

  std::string SetPlaybackSpeed(double speed) {
    PostCoreTask([speed](VlcPlayerCore &core) {
      return core.SetPlaybackSpeed(speed);
    });
    return "";
  }

  std::string SetAudioDelay(int64_t microseconds) {
    PostCoreTask([microseconds](VlcPlayerCore &core) {
      return core.SetAudioDelay(microseconds);
    });
    return "";
  }

  std::string SetSubtitleDelay(int64_t microseconds) {
    PostCoreTask([microseconds](VlcPlayerCore &core) {
      return core.SetSubtitleDelay(microseconds);
    });
    return "";
  }

  std::vector<uint8_t> TakeSnapshot(uint32_t width,
                                    uint32_t height,
                                    std::string *error) {
    // ⚠️ 快照是 libvlc 内部会等待（最多 2 秒轮询文件）的阻塞调用。
    //   本工程（Dart 侧）未使用快照功能，这里保留原同步实现，
    //   但补上 core 空判，避免 core 尚未创建时崩溃。
    auto core = CurrentCore();
    if (core == nullptr) {
      if (error != nullptr) {
        *error = "The VLC player is not ready.";
      }
      return {};
    }
    std::unique_lock<std::mutex> lock(*core_access_mutex_, std::try_to_lock);
    if (!lock.owns_lock()) {
      if (error != nullptr) {
        *error = "The VLC player is busy.";
      }
      return {};
    }
    std::vector<uint8_t> data = core->TakeSnapshot(width, height, error);
    return data;
  }

  EncodableList GetAudioTracks() {
    auto core = CurrentCore();
    if (core == nullptr) {
      return {};
    }
    std::lock_guard<std::mutex> lock(*core_access_mutex_);
    return TrackDescriptions(core->GetAudioTracks());
  }

  std::string SetAudioTrack(int id) {
    auto core = CurrentCore();
    if (core == nullptr) {
      return "The VLC player is not ready.";
    }
    std::lock_guard<std::mutex> lock(*core_access_mutex_);
    return core->SetAudioTrack(id);
  }

  EncodableList GetSubtitleTracks() {
    auto core = CurrentCore();
    if (core == nullptr) {
      return {};
    }
    std::lock_guard<std::mutex> lock(*core_access_mutex_);
    return TrackDescriptions(core->GetSubtitleTracks());
  }

  std::string SetSubtitleTrack(int id) {
    auto core = CurrentCore();
    if (core == nullptr) {
      return "The VLC player is not ready.";
    }
    std::lock_guard<std::mutex> lock(*core_access_mutex_);
    return core->SetSubtitleTrack(id);
  }
  std::string DisableSubtitle() {
    auto core = CurrentCore();
    if (core == nullptr) {
      return "The VLC player is not ready.";
    }
    std::lock_guard<std::mutex> lock(*core_access_mutex_);
    return core->DisableSubtitle();
  }
  std::string AddSubtitle(const std::string &uri) {
    auto core = CurrentCore();
    if (core == nullptr) {
      return "The VLC player is not ready.";
    }
    std::lock_guard<std::mutex> lock(*core_access_mutex_);
    return core->AddSubtitle(uri);
  }
  EncodableMap GetMediaInfo() {
    auto core = CurrentCore();
    if (core == nullptr) {
      return EncodableMap();
    }
    std::lock_guard<std::mutex> lock(*core_access_mutex_);
    return MediaInfo(core->GetMediaInfo());
  }
  EncodableMap GetMediaStats() {
    auto core = CurrentCore();
    if (core == nullptr) {
      return EncodableMap();
    }
    std::lock_guard<std::mutex> lock(*core_access_mutex_);
    return MediaStats(core->GetMediaStats());
  }

  void Dispose() {
    if (disposed_.exchange(true)) {
      return;
    }
    polling_ = false;
    polling_cv_.notify_all();
    if (polling_thread_.joinable()) {
      polling_thread_.join();
    }

    {
      std::lock_guard<std::mutex> lock(event_mutex_);
      event_sink_.reset();
    }
    event_channel_.SetStreamHandler(nullptr);

    // 🔴 2026-11-21：让 libvlc 解码回调立即变成空操作（回调不能捕获 this）。
    token_->disposed.store(true);

    // 🔴 2026-11-21：core 的销毁（stop + player_.reset() + instance_.reset()）
    //   在 libvlc 里可能阻塞数秒 ⇒ 放到后台线程执行，**不占平台线程**。
    //   · 生命周期改由 shared_ptr 引用计数保证：后台任务持有一份副本。
    //   · core_access_mutex_ 防止「raster 线程正在拷贝像素」与
    //     「后台 程正在销毁 core」撞在一起。
    //   · core 在**创建任务**里产生（创建也是后台任务）⇒ 销毁任务排在创建之后，
    //     执行时再从 holder 取 core，避免「销毁先于创建 ⇒ core 泄漏」。
    auto holder = holder_;
    auto access_lock = core_access_mutex_;
    PostTask([state = tasks_, holder, access_lock]() mutable {
      std::shared_ptr<VlcPlayerCore> core;
      {
        std::lock_guard<std::mutex> lock(holder->mutex);
        core = holder->core;
        holder->core.reset();
      }
      if (core != nullptr) {
        std::lock_guard<std::mutex> lock(*access_lock);
        core->Dispose();
      }
      // 队列排空后让后台线程自行退出（不 join，避免占住平台线程）。
      state->running.store(false);
      state->cv.notify_all();
    });
    if (texture_id_ != -1) {
      texture_registrar_->UnregisterTexture(texture_id_);
      texture_id_ = -1;
    }
    texture_.reset();
  }

 private:
  /// 🔴 2026-11-21：后台任务队列的共享状态。
  ///
  /// 单独抽成结构体是为了让**后台线程自己持有一份 shared_ptr**：
  /// 线程退出前状态一定还活着 ⇒ 不会出现「线程还在跑、状态已被析构」的 UAF。
  struct TaskQueue {
    std::mutex mutex;
    std::condition_variable cv;
    std::deque<std::function<void()>> tasks;
    std::atomic<bool> running{true};
  };

  /// 启动后台工作线程（detached：不 join，避免占用平台线程）。
  void StartWorker() {
    auto state = tasks_;
    std::thread([state] {
      while (true) {
        std::function<void()> task;
        {
          std::unique_lock<std::mutex> lock(state->mutex);
          state->cv.wait(lock, [&] {
            return !state->running.load() || !state->tasks.empty();
          });
          if (state->tasks.empty()) {
            if (!state->running.load()) {
              return;
            }
            continue;
          }
          task = std::move(state->tasks.front());
          state->tasks.pop_front();
        }
        try {
          task();
        } catch (...) {
          // 后台任务异常不能影响播放器其它功能。
        }
      }
    }).detach();
  }

  /// 把任务投递到后台线程（平台线程立即返回）。
  void PostTask(std::function<void()> task) {
    auto state = tasks_;
    {
      std::lock_guard<std::mutex> lock(state->mutex);
      if (!state->running.load()) {
        return;
      }
      state->tasks.push_back(std::move(task));
    }
    state->cv.notify_one();
  }

  /// 取当前 core（可能为空：core 尚未在后台线程创建完成，或已销毁）。
  ///
  /// 🔴 2026-11-21：已 disposed 时直接返回空 —— 避免在 core 被销毁的窗口里
  ///   拿到副本后再调用它的方法（libvlc 内部已释放 ⇒ UAF 风险）。
  std::shared_ptr<VlcPlayerCore> CurrentCore() const {
    if (disposed_.load()) {
      return nullptr;
    }
    std::lock_guard<std::mutex> lock(holder_->mutex);
    if (disposed_.load()) {
      return nullptr;
    }
    return holder_->core;
  }

  /// 🔴🔴🔴 2026-11-21：**所有 libvlc 阻塞调用的统一入口**。
  ///
  /// 把一次 core 操作投递到后台线程队列：
  ///   · 平台线程立即返回，绝不等待（Great Thread Merge ⇒ 等待=UI 冻结）；
  ///   · FIFO 保证「core 创建 → setSource → play → seek…」顺序；
  ///   · core 为空说明初始化失败 → 记 init_error 并跳过。
  template <typename Operation>
  void PostCoreTask(Operation operation) {
    auto holder = holder_;
    auto access_lock = core_access_mutex_;
    PostTask([holder, access_lock, operation]() mutable {
      std::shared_ptr<VlcPlayerCore> core;
      {
        std::lock_guard<std::mutex> lock(holder->mutex);
        core = holder->core;
      }
      if (core == nullptr) {
        // 已销毁 ⇒ 静默跳过（不要再写错误，避免污染状态）。
        return;
      }
      std::string error;
      {
        std::lock_guard<std::mutex> lock(*access_lock);
        error = operation(*core);
      }
      if (!error.empty()) {
        // 🔴 2026-11-21：操作级错误（setSource/seek/…）只**记录并回报一次**，
        //   不能当成初始化失败（否则会永久停掉状态上报）。
        std::lock_guard<std::mutex> lock(holder->mutex);
        holder->op_error = error;
      }
    });
  }

  // 🔴 2026-11-21：RunAndSendSnapshot 已移除 —— 它在**平台线程**上执行
  //   libvlc 调用（阻塞）。现在所有 libvlc 调用都走 PostCoreTask（后台线程），
  //   状态由 500ms 的轮询线程通过 SendSnapshot 统一上报。

  const FlutterDesktopPixelBuffer *CopyPixelBuffer(size_t width,
                                                   size_t height) {
    // 🔴 2026-11-21：与后台线程的 core 销毁互斥，避免销毁中还在拷贝像素。
    //   core 现在是异步创建的 ⇒ 可能还没建好，返回 nullptr 让 Flutter 重试。
    //   ⚠️ 用 try_lock：后台线程正在做 libvlc 阻塞调用时**不阻塞 raster 线程**
    //   （否则 Dispose 里 join 轮询线程会把平台线程拖住数秒）。
    auto core = CurrentCore();
    if (core == nullptr) {
      return nullptr;
    }
    std::unique_lock<std::mutex> lock(*core_access_mutex_, std::try_to_lock);
    if (!lock.owns_lock() || disposed_.load()) {
      return nullptr;
    }
    const uint8_t *buffer = nullptr;
    uint32_t pixel_width = 0;
    uint32_t pixel_height = 0;
    if (!core->CopyPixels(&buffer, &pixel_width, &pixel_height)) {
      return nullptr;
    }
    pixel_buffer_.buffer = buffer;
    pixel_buffer_.width = pixel_width;
    pixel_buffer_.height = pixel_height;
    pixel_buffer_.release_callback = nullptr;
    pixel_buffer_.release_context = nullptr;
    return &pixel_buffer_;
  }

  void SendSnapshot(bool lock_messenger = false, bool force = false) {
    if (disposed_.load()) {
      return;
    }
    auto core = CurrentCore();
    // 🔴 2026-11-21：core 现在是后台线程异步创建的 ⇒ 失败只能通过事件通道
    //   回报给 Dart（不再有 MethodChannel 的同步错误返回）。
    std::string init_error;
    std::string op_error;
    {
      std::lock_guard<std::mutex> lock(holder_->mutex);
      init_error = holder_->init_error;
      op_error = holder_->op_error;
    }
    const std::string pending_error =
        init_error.empty() ? op_error : init_error;
    if (!pending_error.empty()) {
      {
        std::lock_guard<std::mutex> lock(event_mutex_);
        if (!event_sink_ || reported_init_error_ == pending_error) {
          // 没有 sink ⇒ 保留错误，下次轮询再报；已报过 ⇒ 不重复。
          return;
        }
        reported_init_error_ = pending_error;
      }
      if (!op_error.empty() && init_error.empty()) {
        // 操作级错误回报一次后清空，避免永久阻断状态上报。
        std::lock_guard<std::mutex> lock(holder_->mutex);
        holder_->op_error.clear();
      }
      std::lock_guard<std::mutex> lock(event_mutex_);
      if (!event_sink_) {
        return;
      }
      EncodableMap event;
      event[EncodableValue("state")] = EncodableValue("error");
      event[EncodableValue("errorCode")] = EncodableValue("playback_error");
      event[EncodableValue("errorDescription")] = EncodableValue(pending_error);
      event_sink_->Success(EncodableValue(event));
      return;
    }
    if (core == nullptr) {
      return;
    }
    {
      std::lock_guard<std::mutex> lock(event_mutex_);
      if (!event_sink_) {
        return;
      }
    }

    VlcSnapshot snapshot;
    {
      // 🔴 2026-11-21：与后台线程的 core 销毁互斥（避免销毁中读快照）。
      //   ⚠️ 用 try_lock：后台线程正在做 libvlc 阻塞调用时**不阻塞轮询线程**
      //   （Dispose 会在平台线程 join 轮询线程 ⇒ 阻塞会拖住平台线程）。
      std::unique_lock<std::mutex> lock(*core_access_mutex_, std::try_to_lock);
      if (!lock.owns_lock()) {
        return;
      }
      snapshot = core->Snapshot();
    }

    std::lock_guard<std::mutex> lock(event_mutex_);
    if (!event_sink_) {
      return;
    }
    if (!force && has_last_sent_snapshot_ &&
        snapshot == last_sent_snapshot_) {
      return;
    }
    last_sent_snapshot_ = snapshot;
    has_last_sent_snapshot_ = true;

    EncodableMap event;
    event[EncodableValue("state")] = EncodableValue(snapshot.state);
    event[EncodableValue("position")] = EncodableValue(snapshot.position);
    event[EncodableValue("duration")] = EncodableValue(snapshot.duration);
    event[EncodableValue("volume")] = EncodableValue(snapshot.volume);
    event[EncodableValue("playbackSpeed")] =
        EncodableValue(snapshot.playback_speed);
    event[EncodableValue("audioDelay")] =
        EncodableValue(snapshot.audio_delay);
    event[EncodableValue("subtitleDelay")] =
        EncodableValue(snapshot.subtitle_delay);
    event[EncodableValue("isReady")] = EncodableValue(snapshot.is_ready);
    event[EncodableValue("isSeekable")] = EncodableValue(snapshot.is_seekable);
    event[EncodableValue("isLive")] = EncodableValue(snapshot.is_live);
    if (snapshot.video_width > 0 && snapshot.video_height > 0) {
      EncodableMap video_size;
      video_size[EncodableValue("width")] =
          EncodableValue(snapshot.video_width);
      video_size[EncodableValue("height")] =
          EncodableValue(snapshot.video_height);
      event[EncodableValue("videoSize")] = EncodableValue(video_size);
    }
    if (snapshot.buffering_progress >= 0.0) {
      event[EncodableValue("bufferingProgress")] =
          EncodableValue(snapshot.buffering_progress);
    }
    if (!snapshot.error_description.empty()) {
      const std::string error_code =
          snapshot.error_code.empty() ? "playback_error" : snapshot.error_code;
      event[EncodableValue("errorCode")] = EncodableValue(error_code);
      event[EncodableValue("errorDescription")] =
          EncodableValue(snapshot.error_description);
    }

    if (lock_messenger && messenger_ref_ != nullptr) {
      FlutterDesktopMessengerLock(messenger_ref_);
      if (FlutterDesktopMessengerIsAvailable(messenger_ref_)) {
        event_sink_->Success(EncodableValue(event));
      }
      FlutterDesktopMessengerUnlock(messenger_ref_);
      return;
    }
    event_sink_->Success(EncodableValue(event));
  }

  flutter::TextureRegistrar *texture_registrar_;
  FlutterDesktopMessengerRef messenger_ref_;
  flutter::EventChannel<EncodableValue> event_channel_;
  std::unique_ptr<flutter::EventSink<EncodableValue>> event_sink_;
  std::mutex event_mutex_;
  bool has_last_sent_snapshot_ = false;
  VlcSnapshot last_sent_snapshot_;
  // 🔴 2026-11-21：记录已回报过的初始化错误，避免每 500ms 重复推同一错误。
  std::string reported_init_error_;

  // 🔴🔴🔴 2026-11-21：core 的跨线程持有器。
  //   core 现在在**后台线程**创建（VLC::Instance 初始化要数秒，绝不能放平台线程），
  //   所以平台线程拿到播放器对象时 core 可能还不存在 ⇒ 用 holder 统一持有。
  std::shared_ptr<VlcCoreHolder> holder_ = std::make_shared<VlcCoreHolder>();
  // 🔴 2026-11-21：libvlc 解码线程回调不能捕获 this（对象可能已析构）⇒ 用 token。
  std::shared_ptr<VlcFrameToken> token_ = std::make_shared<VlcFrameToken>();
  // 🔴 2026-11-21：保护 core 的并发访问（raster 线程拷贝像素 vs 后台线程销毁）。
  // 🔴 2026-11-21：用 shared_ptr 持有，后台任务捕获的是**副本**而不是 this
  //   ⇒ 播放器对象先被销毁也不会 use-after-free。
  std::shared_ptr<std::mutex> core_access_mutex_ = std::make_shared<std::mutex>();
  std::atomic<bool> disposed_ = false;

  // 🔴 2026-11-21：后台任务队列（承载阻塞的 libvlc 调用）。
  std::shared_ptr<TaskQueue> tasks_ = std::make_shared<TaskQueue>();

  std::atomic<bool> polling_ = false;
  std::thread polling_thread_;
  std::mutex polling_mutex_;
  std::condition_variable polling_cv_;

  std::unique_ptr<flutter::TextureVariant> texture_;
  int64_t texture_id_ = -1;
  FlutterDesktopPixelBuffer pixel_buffer_ = {};
};

// static
void VlcPlayerPlugin::RegisterWithRegistrar(
    flutter::PluginRegistrarWindows *registrar) {
  RegisterWithRegistrar(registrar, nullptr);
}

void VlcPlayerPlugin::RegisterWithRegistrar(
    flutter::PluginRegistrarWindows *registrar,
    FlutterDesktopPluginRegistrarRef core_registrar) {
  auto channel =
      std::make_unique<flutter::MethodChannel<EncodableValue>>(
          registrar->messenger(), "vlc_player",
          &flutter::StandardMethodCodec::GetInstance());

  FlutterDesktopMessengerRef messenger_ref = nullptr;
  if (core_registrar != nullptr) {
    FlutterDesktopMessengerRef registrar_messenger =
        FlutterDesktopPluginRegistrarGetMessenger(core_registrar);
    if (registrar_messenger != nullptr) {
      messenger_ref = FlutterDesktopMessengerAddRef(registrar_messenger);
    }
  }

  auto plugin = std::make_unique<VlcPlayerPlugin>(
      registrar->messenger(), registrar->texture_registrar(), messenger_ref);

  channel->SetMethodCallHandler(
      [plugin_pointer = plugin.get()](const auto &call, auto result) {
        plugin_pointer->HandleMethodCall(call, std::move(result));
      });

  registrar->AddPlugin(std::move(plugin));
}

VlcPlayerPlugin::VlcPlayerPlugin(flutter::BinaryMessenger *messenger,
                                 flutter::TextureRegistrar *texture_registrar,
                                 FlutterDesktopMessengerRef messenger_ref)
    : messenger_(messenger),
      texture_registrar_(texture_registrar),
      messenger_ref_(messenger_ref) {}

VlcPlayerPlugin::~VlcPlayerPlugin() {
  players_.clear();
  if (messenger_ref_ != nullptr) {
    FlutterDesktopMessengerRelease(messenger_ref_);
    messenger_ref_ = nullptr;
  }
}

void VlcPlayerPlugin::HandleMethodCall(
    const flutter::MethodCall<EncodableValue> &method_call,
    std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
  const auto *arguments = std::get_if<EncodableMap>(method_call.arguments());

  if (method_call.method_name() == "create") {
    std::string runtime_error;
    if (!ConfigureVlcRuntime(&runtime_error)) {
      result->Error("vlc_not_found", runtime_error);
      return;
    }

    const auto options = arguments == nullptr
                             ? std::vector<std::string>()
                             : ReadStringList(*arguments, "options");
    const int64_t view_id = next_view_id_++;
    auto player = std::make_unique<WindowsVlcPlayer>(
        view_id, messenger_, texture_registrar_, messenger_ref_, options);
    if (!player->is_valid()) {
      result->Error("create_failed", player->error());
      return;
    }

    const int64_t texture_id = player->texture_id();
    players_[view_id] = std::move(player);

    EncodableMap response;
    response[EncodableValue("viewId")] = EncodableValue(view_id);
    response[EncodableValue("textureId")] = EncodableValue(texture_id);
    result->Success(EncodableValue(response));
    return;
  }

  if (arguments == nullptr) {
    result->Error("invalid_args", "A valid argument map is required.");
    return;
  }

  int64_t view_id = 0;
  if (!ReadInt64(*arguments, "viewId", &view_id)) {
    result->Error("invalid_args", "A valid viewId is required.");
    return;
  }

  if (method_call.method_name() == "dispose") {
    DisposePlayer(view_id);
    result->Success();
    return;
  }

  WindowsVlcPlayer *player = FindPlayer(*arguments, result.get());
  if (player == nullptr) {
    return;
  }

  std::string error;
  if (method_call.method_name() == "setSource") {
    int64_t start_position = 0;
    if (ReadInt64(*arguments, "startPosition", &start_position) &&
        start_position < 0) {
      result->Error("invalid_args",
                    "A non-negative startPosition is required.");
      return;
    }
    error = player->SetSource(ReadString(*arguments, "uri"),
                              ReadHeaders(*arguments),
                              ReadStringList(*arguments, "mediaOptions"),
                              start_position,
                              ReadBool(*arguments, "autoPlay"));
    if (error == "A non-empty uri is required.") {
      result->Error("invalid_args", error);
      return;
    }
  } else if (method_call.method_name() == "play") {
    error = player->Play();
  } else if (method_call.method_name() == "pause") {
    error = player->Pause();
  } else if (method_call.method_name() == "stop") {
    error = player->Stop();
  } else if (method_call.method_name() == "seekTo") {
    int64_t position = 0;
    if (!ReadInt64(*arguments, "position", &position) || position < 0) {
      result->Error("invalid_args", "A non-negative position is required.");
      return;
    }
    error = player->SeekTo(position);
  } else if (method_call.method_name() == "setVolume") {
    int64_t volume = 0;
    if (!ReadInt64(*arguments, "volume", &volume)) {
      result->Error("invalid_args", "A volume value is required.");
      return;
    }
    error = player->SetVolume(static_cast<int>(volume));
  } else if (method_call.method_name() == "setPlaybackSpeed") {
    double speed = 0;
    if (!ReadDouble(*arguments, "speed", &speed) ||
        !std::isfinite(speed) || speed <= 0) {
      result->Error("invalid_args",
                    "A finite positive playback speed is required.");
      return;
    }
    error = player->SetPlaybackSpeed(speed);
  } else if (method_call.method_name() == "setAudioDelay") {
    int64_t delay = 0;
    if (!ReadInt64(*arguments, "delay", &delay)) {
      result->Error("invalid_args", "An audio delay value is required.");
      return;
    }
    error = player->SetAudioDelay(delay);
  } else if (method_call.method_name() == "setSubtitleDelay") {
    int64_t delay = 0;
    if (!ReadInt64(*arguments, "delay", &delay)) {
      result->Error("invalid_args", "A subtitle delay value is required.");
      return;
    }
    error = player->SetSubtitleDelay(delay);
  } else if (method_call.method_name() == "takeSnapshot") {
    int64_t width = 0;
    int64_t height = 0;
    if (ReadInt64(*arguments, "width", &width) && width <= 0) {
      result->Error("invalid_args", "Snapshot dimensions must be positive.");
      return;
    }
    if (ReadInt64(*arguments, "height", &height) && height <= 0) {
      result->Error("invalid_args", "Snapshot dimensions must be positive.");
      return;
    }
    std::string snapshot_error;
    const std::vector<uint8_t> data = player->TakeSnapshot(
        static_cast<uint32_t>(width), static_cast<uint32_t>(height),
        &snapshot_error);
    if (!snapshot_error.empty()) {
      result->Error("snapshot_failed", snapshot_error);
      return;
    }
    result->Success(EncodableValue(data));
    return;
  } else if (method_call.method_name() == "getAudioTracks") {
    result->Success(EncodableValue(player->GetAudioTracks()));
    return;
  } else if (method_call.method_name() == "setAudioTrack") {
    int64_t id = 0;
    if (!ReadInt64(*arguments, "id", &id) || id < 0) {
      result->Error("invalid_args",
                    "A non-negative audio track id is required.");
      return;
    }
    error = player->SetAudioTrack(static_cast<int>(id));
  } else if (method_call.method_name() == "getSubtitleTracks") {
    result->Success(EncodableValue(player->GetSubtitleTracks()));
    return;
  } else if (method_call.method_name() == "setSubtitleTrack") {
    int64_t id = 0;
    if (!ReadInt64(*arguments, "id", &id) || id < 0) {
      result->Error("invalid_args",
                    "A non-negative subtitle track id is required.");
      return;
    }
    error = player->SetSubtitleTrack(static_cast<int>(id));
  } else if (method_call.method_name() == "disableSubtitle") {
    error = player->DisableSubtitle();
  } else if (method_call.method_name() == "addSubtitle") {
    error = player->AddSubtitle(ReadString(*arguments, "uri"));
    if (error == "A non-empty subtitle uri is required.") {
      result->Error("invalid_args", error);
      return;
    }
  } else if (method_call.method_name() == "getMediaInfo") {
    result->Success(EncodableValue(player->GetMediaInfo()));
    return;
  } else if (method_call.method_name() == "getMediaStats") {
    result->Success(EncodableValue(player->GetMediaStats()));
    return;
  } else {
    result->NotImplemented();
    return;
  }

  if (!error.empty()) {
    result->Error("vlc_error", error);
    return;
  }
  result->Success();
}

WindowsVlcPlayer *VlcPlayerPlugin::FindPlayer(
    const EncodableMap &arguments,
    flutter::MethodResult<EncodableValue> *result) {
  int64_t view_id = 0;
  if (!ReadInt64(arguments, "viewId", &view_id)) {
    result->Error("invalid_args", "A valid viewId is required.");
    return nullptr;
  }

  auto it = players_.find(view_id);
  if (it == players_.end()) {
    result->Error("player_not_found",
                  "No vlc_player player exists for viewId " +
                      std::to_string(view_id) + ".");
    return nullptr;
  }
  return it->second.get();
}

void VlcPlayerPlugin::DisposePlayer(int64_t view_id) {
  auto it = players_.find(view_id);
  if (it != players_.end()) {
    players_.erase(it);
  }
}

}  // namespace vlc_player
