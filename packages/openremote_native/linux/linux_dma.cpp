// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "linux_desktop.h"
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <GLES2/gl2ext.h>
#include <drm_fourcc.h>
#include <gbm.h>
#include <va/va.h>
#include <va/va_drmcommon.h>
#include <fcntl.h>
#include <unistd.h>
#include <cstdio>

namespace openremote_linux {
namespace {
// Import the compositor buffer as a texture and write into the encoder's
// actual NV12 allocation. No CPU readback or staging upload on this path.
struct Converter {
  int fd = -1;
  gbm_device* gbm = nullptr;
  EGLDisplay display = EGL_NO_DISPLAY;
  EGLContext ctx = EGL_NO_CONTEXT;
  GLuint program = 0, fbo = 0;
  PFNGLEGLIMAGETARGETTEXTURE2DOESPROC bind = nullptr;
  std::string path;
  ~Converter() {
    if (display) {
      eglMakeCurrent(display,EGL_NO_SURFACE,EGL_NO_SURFACE,EGL_NO_CONTEXT);
      if (ctx) eglDestroyContext(display,ctx);
      eglTerminate(display);
    }
    if (gbm) gbm_device_destroy(gbm);
    if (fd >= 0) close(fd);
  }
  bool Shader(GLenum type,const char* src) {
    GLuint shader = glCreateShader(type);
    glShaderSource(shader,1,&src,nullptr);
    glCompileShader(shader);
    GLint ok = 0;
    glGetShaderiv(shader,GL_COMPILE_STATUS,&ok);
    if (ok) glAttachShader(program,shader);
    glDeleteShader(shader);
    return ok;
  }
  bool Init(const std::string& device) {
    path = device;
    fd = open(path.c_str(),O_RDWR|O_CLOEXEC);
    if (fd < 0 || !(gbm = gbm_create_device(fd))) return false;
    display = eglGetPlatformDisplay(EGL_PLATFORM_GBM_KHR,gbm,nullptr);
    if (!display || !eglInitialize(display,nullptr,nullptr) || !eglBindAPI(EGL_OPENGL_ES_API)) return false;
    EGLint attr[] = {EGL_CONTEXT_CLIENT_VERSION,3,EGL_NONE};
    ctx = eglCreateContext(display,EGL_NO_CONFIG_KHR,EGL_NO_CONTEXT,attr);
    if (!ctx || !eglMakeCurrent(display,EGL_NO_SURFACE,EGL_NO_SURFACE,ctx)) return false;
    bind = reinterpret_cast<PFNGLEGLIMAGETARGETTEXTURE2DOESPROC>(eglGetProcAddress("glEGLImageTargetTexture2DOES"));
    if (!bind) return false;
    program = glCreateProgram();
    if (!Shader(GL_VERTEX_SHADER,R"(#version 300 es
      out vec2 uv;
      uniform bool flip;
      void main(){
        vec2 p=vec2((gl_VertexID<<1)&2,gl_VertexID&2);
        gl_Position=vec4(2.0*p-1.0,0.0,1.0);
        uv=vec2(p.x,flip?1.0-p.y:p.y);
      })") || !Shader(GL_FRAGMENT_SHADER,R"(#version 300 es
      precision highp float;
      in vec2 uv;
      uniform sampler2D src;
      uniform bool chroma;
      out vec4 pixel;
      void main(){
        vec3 c=texture(src,uv).rgb;
        float y=dot(c,vec3(0.2126,0.7152,0.0722));
        vec2 cbcr=vec2(c.b-y,c.r-y)/vec2(1.8556,1.5748);
        pixel=chroma?vec4((128.0+224.0*cbcr)/255.0,0.0,1.0)
                    :vec4((16.0+219.0*y)/255.0,0.0,0.0,1.0);
      })")) return false;
    glLinkProgram(program);
    GLint ok = 0;
    glGetProgramiv(program,GL_LINK_STATUS,&ok);
    if (!ok) return false;
    glUseProgram(program);
    glDisable(GL_DITHER);
    glGenFramebuffers(1,&fbo);
    glBindFramebuffer(GL_FRAMEBUFFER,fbo);
    return glGetError()==GL_NO_ERROR;
  }

  bool Texture(GLuint name,int w,int h,int format,int planeFD,int pitch,int offset,uint64_t mod) {
    EGLAttrib args[] = {EGL_WIDTH,w,EGL_HEIGHT,h,EGL_LINUX_DRM_FOURCC_EXT,format,
        EGL_DMA_BUF_PLANE0_FD_EXT,planeFD,EGL_DMA_BUF_PLANE0_OFFSET_EXT,offset,
        EGL_DMA_BUF_PLANE0_PITCH_EXT,pitch,
        EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT,EGLAttrib(uint32_t(mod)),
        EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT,EGLAttrib(mod>>32),EGL_NONE};
    if (mod==DRM_FORMAT_MOD_INVALID) args[12]=EGL_NONE;
    EGLImage image = eglCreateImage(display,EGL_NO_CONTEXT,EGL_LINUX_DMA_BUF_EXT,nullptr,args);
    if (!image) return false;
    glBindTexture(GL_TEXTURE_2D,name);
    bind(GL_TEXTURE_2D,image);
    eglDestroyImage(display,image);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MIN_FILTER,GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MAG_FILTER,GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_WRAP_S,GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_WRAP_T,GL_CLAMP_TO_EDGE);
    return glGetError()==GL_NO_ERROR;
  }
  bool Convert(const DmaImage& src,int w,int h,const VADRMPRIMESurfaceDescriptor& desc) {
    if (desc.num_layers != 2 || desc.layers[0].drm_format!=DRM_FORMAT_R8 ||
        desc.layers[1].drm_format!=DRM_FORMAT_GR88) return false;
    GLuint textures[3]{};
    glGenTextures(3,textures);
    bool ok = Texture(textures[0],src.width,src.height,src.format,src.fd,src.stride,0,src.modifier);
    glUniform1i(glGetUniformLocation(program,"flip"),src.flipped);
    for (int i=0; ok && i<2; ++i) {
      const auto& layer = desc.layers[i];
      if (layer.num_planes!=1 || layer.object_index[0]>=desc.num_objects) { ok=false; break; }
      const auto& obj = desc.objects[layer.object_index[0]];
      if (!Texture(textures[i+1],w>>i,h>>i,layer.drm_format,obj.fd,
                   layer.pitch[0],layer.offset[0],obj.drm_format_modifier)) { ok=false; break; }
      glBindTexture(GL_TEXTURE_2D,textures[0]);
      glFramebufferTexture2D(GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,textures[i+1],0);
      if (glCheckFramebufferStatus(GL_FRAMEBUFFER)!=GL_FRAMEBUFFER_COMPLETE) { ok=false; break; }
      glViewport(0,0,w>>i,h>>i);
      glUniform1i(glGetUniformLocation(program,"chroma"),i);
      glDrawArrays(GL_TRIANGLES,0,3);
      ok = glGetError()==GL_NO_ERROR;
    }
    // Don't recycle the source or pass the VA surface on before GPU writes finish.
    glFinish();
    glDeleteTextures(3,textures);
    return ok && glGetError()==GL_NO_ERROR;
  }
};
} // namespace

bool DmaToVa(const std::string& device,const DmaImage& src,void* display,uint32_t surface,int w,int h) {
  thread_local std::unique_ptr<Converter> context;
  if (!context || context->path != device) {
    context.reset();
    auto next = std::make_unique<Converter>();
    if (!next->Init(device)) return false;
    context = std::move(next);
  }
  VADRMPRIMESurfaceDescriptor desc{};
  if (vaSyncSurface(display,surface)!=VA_STATUS_SUCCESS ||
      vaExportSurfaceHandle(display,surface,VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2,
          VA_EXPORT_SURFACE_WRITE_ONLY | VA_EXPORT_SURFACE_SEPARATE_LAYERS,&desc)!=VA_STATUS_SUCCESS)
    return false;
  const bool ok = context->Convert(src,w,h,desc);
  for (uint32_t i=0; i<desc.num_objects; ++i) close(desc.objects[i].fd);
  return ok;
}
}  // namespace openremote_linux
