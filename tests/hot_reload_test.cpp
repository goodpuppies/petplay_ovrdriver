// Driver hot reload (src/shim.zig, HOT-RELOAD.md) against fake SteamVR interfaces, no SteamVR:
// load the shim, bring the HMD and controllers up, hold a control-socket session, then replace
// driver_petplay_impl.so twice and check SteamVR's view (devices, input components, display
// component, the socket session) carries on unchanged.
// Usage: hot_reload_test <driver_petplay.so> <driver_petplay_impl.so>
#include "openvr_driver.h"
#include <dlfcn.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <poll.h>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <cerrno>
#include <filesystem>
#include <mutex>
#include <string>
#include <thread>
#include <vector>
namespace fs = std::filesystem;
using namespace std::chrono_literals;

static std::string socket_dir;
struct Settings final : vr::IVRSettings {
 const char *GetSettingsErrorNameFromEnum(vr::EVRSettingsError) override { return "test"; }
 void SetBool(const char*,const char*,bool,vr::EVRSettingsError*) override {}
 void SetInt32(const char*,const char*,int32_t,vr::EVRSettingsError*) override {}
 void SetFloat(const char*,const char*,float,vr::EVRSettingsError*) override {}
 void SetString(const char*,const char*,const char*,vr::EVRSettingsError*) override {}
 bool GetBool(const char*,const char *key,vr::EVRSettingsError *err) override {
  if(err)*err=vr::VRSettingsError_None;
  return !std::strcmp(key,"syntheticHmd") || !std::strcmp(key,"syntheticControllers") || !std::strcmp(key,"hotReload");
 }
 int32_t GetInt32(const char*,const char*,vr::EVRSettingsError *err) override { if(err)*err=vr::VRSettingsError_UnsetSettingHasNoDefault; return 0; }
 float GetFloat(const char*,const char*,vr::EVRSettingsError *err) override { if(err)*err=vr::VRSettingsError_UnsetSettingHasNoDefault; return 0; }
 void GetString(const char*,const char *key,char *out,uint32_t size,vr::EVRSettingsError *err) override {
  out[0]=0; if(err)*err=vr::VRSettingsError_None;
  if(!std::strcmp(key,"socketDirectory")) std::snprintf(out,size,"%s",socket_dir.c_str());
 }
 void RemoveSection(const char*,vr::EVRSettingsError*) override {}
 void RemoveKeyInSection(const char*,const char*,vr::EVRSettingsError*) override {}
};
struct Properties final : vr::IVRProperties {
 vr::ETrackedPropertyError ReadPropertyBatch(vr::PropertyContainerHandle_t,vr::PropertyRead_t*,uint32_t) override { return vr::TrackedProp_Success; }
 vr::ETrackedPropertyError WritePropertyBatch(vr::PropertyContainerHandle_t,vr::PropertyWrite_t*,uint32_t) override { return vr::TrackedProp_Success; }
 const char *GetPropErrorNameFromEnum(vr::ETrackedPropertyError) override { return "test"; }
 vr::PropertyContainerHandle_t TrackedDeviceToPropertyContainer(vr::TrackedDeviceIndex_t index) override { return 1000+index; }
};
struct Added { std::string serial; vr::ITrackedDeviceServerDriver *device; };
struct Host final : vr::IVRServerDriverHost {
 std::mutex m; std::vector<Added> added; unsigned poses=0, events=0;
 bool TrackedDeviceAdded(const char *serial,vr::ETrackedDeviceClass,vr::ITrackedDeviceServerDriver *d) override { std::lock_guard l(m); added.push_back({serial,d}); return true; }
 void TrackedDevicePoseUpdated(uint32_t,const vr::DriverPose_t&,uint32_t) override { std::lock_guard l(m); poses++; }
 void VsyncEvent(double) override {}
 void VendorSpecificEvent(uint32_t,vr::EVREventType,const vr::VREvent_Data_t&,double) override { std::lock_guard l(m); events++; }
 bool IsExiting() override { return false; }
 bool PollNextEvent(vr::VREvent_t*,uint32_t) override { return false; }
 void GetRawTrackedDevicePoses(float,vr::TrackedDevicePose_t*,uint32_t) override {}
 void RequestRestart(const char*,const char*,const char*,const char*) override {}
 uint32_t GetFrameTimings(vr::Compositor_FrameTiming*,uint32_t) override { return 0; }
 void SetDisplayEyeToHead(uint32_t,const vr::HmdMatrix34_t&,const vr::HmdMatrix34_t&) override {}
 void SetDisplayProjectionRaw(uint32_t,const vr::HmdRect2_t&,const vr::HmdRect2_t&) override {}
 void SetRecommendedRenderTargetSize(uint32_t,uint32_t,uint32_t) override {}
};
struct Input final : vr::IVRDriverInput {
 std::mutex m; unsigned created=0; uint64_t next=1;
 vr::EVRInputError make(vr::VRInputComponentHandle_t *out) { std::lock_guard l(m); created++; *out=next++; return vr::VRInputError_None; }
 vr::EVRInputError CreateBooleanComponent(vr::PropertyContainerHandle_t,const char*,vr::VRInputComponentHandle_t *h) override { return make(h); }
 vr::EVRInputError UpdateBooleanComponent(vr::VRInputComponentHandle_t h,bool,double) override { assert(h && h<next); return vr::VRInputError_None; }
 vr::EVRInputError CreateScalarComponent(vr::PropertyContainerHandle_t,const char*,vr::VRInputComponentHandle_t *h,vr::EVRScalarType,vr::EVRScalarUnits) override { return make(h); }
 vr::EVRInputError UpdateScalarComponent(vr::VRInputComponentHandle_t h,float,double) override { assert(h && h<next); return vr::VRInputError_None; }
 vr::EVRInputError CreateHapticComponent(vr::PropertyContainerHandle_t,const char*,vr::VRInputComponentHandle_t *h) override { return make(h); }
 vr::EVRInputError CreateSkeletonComponent(vr::PropertyContainerHandle_t,const char*,const char*,const char*,vr::EVRSkeletalTrackingLevel,const vr::VRBoneTransform_t*,uint32_t,vr::VRInputComponentHandle_t *h) override { return make(h); }
 vr::EVRInputError UpdateSkeletonComponent(vr::VRInputComponentHandle_t,vr::EVRSkeletalMotionRange,const vr::VRBoneTransform_t*,uint32_t) override { return vr::VRInputError_None; }
 vr::EVRInputError CreatePoseComponent(vr::PropertyContainerHandle_t,const char*,vr::VRInputComponentHandle_t *h) override { return make(h); }
 vr::EVRInputError UpdatePoseComponent(vr::VRInputComponentHandle_t,const vr::HmdMatrix34_t*,double) override { return vr::VRInputError_None; }
 vr::EVRInputError CreateEyeTrackingComponent(vr::PropertyContainerHandle_t,const char*,vr::VRInputComponentHandle_t *h) override { return make(h); }
 vr::EVRInputError UpdateEyeTrackingComponent(vr::VRInputComponentHandle_t,const vr::VREyeTrackingData_t*,double) override { return vr::VRInputError_None; }
};
struct Logger final : vr::IVRDriverLog {
 std::mutex m; std::vector<std::string> lines;
 void Log(const char *line) override { std::lock_guard l(m); lines.push_back(line); std::printf("  driver: %s\n",line); }
 bool saw(const char *needle) { std::lock_guard l(m); for(auto &s:lines) if(s.find(needle)!=std::string::npos) return true; return false; }
};
static Settings settings; static Properties properties; static Host host; static Input input; static Logger logger;
struct Context final : vr::IVRDriverContext {
 void *GetGenericInterface(const char *name,vr::EVRInitError *err) override {
  if(err)*err=vr::VRInitError_None;
  if(!std::strcmp(name,vr::IVRSettings_Version)) return &settings;
  if(!std::strcmp(name,vr::IVRProperties_Version)) return &properties;
  if(!std::strcmp(name,vr::IVRServerDriverHost_Version)) return &host;
  if(!std::strcmp(name,vr::IVRDriverInput_Version)) return &input;
  if(!std::strcmp(name,vr::IVRDriverLog_Version)) return &logger;
  if(err)*err=vr::VRInitError_Init_InterfaceNotFound;
  return nullptr;
 }
 vr::DriverHandle_t GetDriverHandle() override { return 1; }
};

static std::string read_line(int fd) {
 std::string line; char c;
 for(;;) {
  pollfd p{fd,POLLIN,0}; assert(poll(&p,1,3000)==1 && "control socket answer");
  if(read(fd,&c,1)!=1) return line;
  if(c=='\n') return line;
  line+=c;
 }
}
static std::string actor;
static std::string call(int fd,const char *type,int n,const char *payload) {
 char packet[512];
 std::snprintf(packet,sizeof packet,"{\"kind\":\"message\",\"data\":{\"address\":{\"fm\":\"test@x\",\"to\":\"%s\"},\"type\":\"%s:%d\",\"payload\":%s}}\n",actor.c_str(),type,n,payload);
 assert(write(fd,packet,std::strlen(packet))==(ssize_t)std::strlen(packet));
 std::string answer=read_line(fd), want="\""+std::string(type)+":"+std::to_string(n)+"\"";
 if(answer.find(want)==std::string::npos) std::printf("unexpected answer: %s\n",answer.c_str());
 assert(answer.find(want)!=std::string::npos && "answered on the same session");
 return answer;
}
static void ping(int fd,int n) { call(fd,"PING",n,"null"); }
static void replace(const fs::path &from,const fs::path &to) {
 fs::path next=to; next+=".next";
 fs::copy_file(from,next,fs::copy_options::overwrite_existing);
 fs::rename(next,to);
}
static void wait_for(const char *needle) {
 for(int i=0;i<60 && !logger.saw(needle);i++) std::this_thread::sleep_for(100ms);
 assert(logger.saw(needle));
}

int main(int argc,char **argv) {
 setvbuf(stdout,nullptr,_IONBF,0);
 assert(argc==3);
 fs::path dir=fs::temp_directory_path()/("petplay-hot-reload-"+std::to_string(getpid()));
 fs::create_directories(dir/"ipc");
 socket_dir=(dir/"ipc").string();
 fs::permissions(dir/"ipc",fs::perms::owner_all,fs::perm_options::replace);
 fs::copy_file(argv[1],dir/"driver_petplay.so");
 fs::copy_file(argv[2],dir/"driver_petplay_impl.so");
 void *lib=dlopen((dir/"driver_petplay.so").c_str(),RTLD_NOW|RTLD_LOCAL);
 if(!lib){std::fprintf(stderr,"%s\n",dlerror());return 1;}
 auto factory=(void*(*)(const char*,int*))dlsym(lib,"HmdDriverFactory");
 int code=0;
 auto *provider=static_cast<vr::IServerTrackedDeviceProvider*>(factory(vr::IServerTrackedDeviceProvider_Version,&code));
 assert(provider && code==0);
 static Context context;
 assert(provider->Init(&context)==vr::VRInitError_None);
 wait_for("hot reload on");
 std::vector<Added> devices; { std::lock_guard l(host.m); devices=host.added; }
 assert(devices.size()==4 && "HMD, display redirect and two controllers");
 vr::IVRDisplayComponent *display=nullptr;
 for(uint32_t i=0;i<devices.size();i++) {
  assert(devices[i].device->Activate(i)==vr::VRInitError_None);
  if(auto *d=devices[i].device->GetComponent(vr::IVRDisplayComponent_Version)) display=static_cast<vr::IVRDisplayComponent*>(d);
 }
 assert(display);
 uint32_t w0=0,h0=0; display->GetRecommendedRenderTargetSize(&w0,&h0); assert(w0 && h0);
 unsigned components=input.created; assert(components>0);
 provider->RunFrame();

 int fd=socket(AF_UNIX,SOCK_STREAM,0);
 sockaddr_un address{}; address.sun_family=AF_UNIX;
 std::snprintf(address.sun_path,sizeof address.sun_path,"%s/control.sock",socket_dir.c_str());
 for(int i=0;i<30 && connect(fd,(sockaddr*)&address,sizeof address)!=0;i++) std::this_thread::sleep_for(100ms);
 std::string ready=read_line(fd);
 auto at=ready.find("\"actorId\":\""); assert(at!=std::string::npos);
 actor=ready.substr(at+11,ready.find('"',at+11)-at-11);
 ping(fd,1);
 // Live eyes (the lab's 2D mode) are runtime state the next build must keep.
 call(fd,"SETDISPLAYEYES",2,"{\"fovTangents\":[1,1,0.5625,0.5625],\"renderWidth\":1920,\"renderHeight\":1080}");
 display->GetRecommendedRenderTargetSize(&w0,&h0); assert(w0==1920 && h0==1080);

 for(int n=1;n<=2;n++) {
  replace(argv[2],dir/"driver_petplay_impl.so");
  char done[64]; std::snprintf(done,sizeof done,"hot reload %d:",n);
  wait_for(done);
  { std::lock_guard l(host.m); assert(host.added.size()==devices.size() && "no device registered twice"); }
  assert(input.created==components && "no input component created twice");
  uint32_t w=0,h=0; display->GetRecommendedRenderTargetSize(&w,&h); assert(w==w0 && h==h0);
  for(auto &d:devices) (void)d.device->GetPose();
  provider->RunFrame();
  ping(fd,10+n);
  std::printf("PASS reload %d: devices, input components, display and the control session carried over\n",n);
 }
 close(fd);
 provider->Cleanup();
 fs::remove_all(dir);
 std::printf("PASS hot reload: two swaps of driver_petplay_impl.so under a live provider\n");
 return 0;
}
