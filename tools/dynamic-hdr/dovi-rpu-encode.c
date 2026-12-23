// usage: mkdovi in.mp4 out.mkv pq|hlg   -- decodes HEVC, attaches an identity Dolby Vision RPU per frame, encodes with libx265 -dolbyvision 1
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/dovi_meta.h>
#include <libavutil/opt.h>
#include <libavutil/imgutils.h>
#include <string.h>
#include <stdlib.h>
static void die(const char*m,int r){char b[200]="";if(r)av_strerror(r,b,200);fprintf(stderr,"%s %s\n",m,b);exit(1);}
int main(int c,char**v){
  int hlg=!strcmp(v[3],"hlg");
  AVFormatContext*ic=0;if(avformat_open_input(&ic,v[1],0,0)<0)die("open",0);avformat_find_stream_info(ic,0);
  int vi=av_find_best_stream(ic,AVMEDIA_TYPE_VIDEO,-1,-1,0,0);AVStream*is=ic->streams[vi];
  const AVCodec*dc=avcodec_find_decoder(is->codecpar->codec_id);AVCodecContext*dx=avcodec_alloc_context3(dc);avcodec_parameters_to_context(dx,is->codecpar);avcodec_open2(dx,dc,0);
  const AVCodec*ec=avcodec_find_encoder_by_name("libx265");AVCodecContext*ex=avcodec_alloc_context3(ec);
  ex->width=is->codecpar->width;ex->height=is->codecpar->height;ex->pix_fmt=AV_PIX_FMT_YUV420P10LE;ex->time_base=(AVRational){1,24};ex->framerate=(AVRational){24,1};
  ex->color_primaries=AVCOL_PRI_BT2020;ex->color_trc=hlg?AVCOL_TRC_ARIB_STD_B67:AVCOL_TRC_SMPTE2084;ex->colorspace=AVCOL_SPC_BT2020_NCL;ex->color_range=AVCOL_RANGE_MPEG;
  ex->flags|=AV_CODEC_FLAG_GLOBAL_HEADER;ex->max_b_frames=2;ex->gop_size=24;
  av_opt_set(ex->priv_data,"dolbyvision","1",0);
  av_opt_set(ex->priv_data,"x265-params",hlg?"log-level=error:hrd=1:aud=1:vbv-bufsize=60000:vbv-maxrate=60000:repeat-headers=1:keyint=24:bframes=2:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc":"log-level=error:hrd=1:aud=1:vbv-bufsize=60000:vbv-maxrate=60000:repeat-headers=1:keyint=24:bframes=2:hdr10=1:hdr10-opt=0:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400",0);
  int r=avcodec_open2(ex,ec,0);if(r<0)die("enc open",r);
  AVFormatContext*oc=0;avformat_alloc_output_context2(&oc,0,0,v[2]);AVStream*os=avformat_new_stream(oc,0);avcodec_parameters_from_context(os->codecpar,ex);os->time_base=ex->time_base;
  fprintf(stderr,"coded side data: %d\n",ex->nb_coded_side_data);
  avio_open(&oc->pb,v[2],AVIO_FLAG_WRITE);r=avformat_write_header(oc,0);if(r<0)die("hdr",r);
  AVPacket*p=av_packet_alloc(),*q=av_packet_alloc();AVFrame*f=av_frame_alloc();long n=0;
  int flush=0;
  while(1){
    int got=0;
    if(!flush){r=av_read_frame(ic,p);if(r<0){flush=1;avcodec_send_packet(dx,0);} else {if(p->stream_index==vi)avcodec_send_packet(dx,p);av_packet_unref(p);}}
    else {/*decoder drained below*/}
    while(avcodec_receive_frame(dx,f)>=0){
      size_t sz;AVDOVIMetadata*m=av_dovi_metadata_alloc(&sz);
      AVDOVIRpuDataHeader*h=av_dovi_get_header(m);AVDOVIDataMapping*map=av_dovi_get_mapping(m);AVDOVIColorMetadata*col=av_dovi_get_color(m);
      h->rpu_type=2;h->rpu_format=18;h->vdr_rpu_profile=1;h->vdr_rpu_level=0;h->chroma_resampling_explicit_filter_flag=0;h->coef_data_type=0;h->coef_log2_denom=23;h->vdr_rpu_normalized_idc=1;h->bl_video_full_range_flag=0;
      h->bl_bit_depth=10;h->el_bit_depth=10;h->vdr_bit_depth=12;h->spatial_resampling_filter_flag=0;h->el_spatial_resampling_filter_flag=0;h->disable_residual_flag=1;
      map->num_x_partitions=1;map->num_y_partitions=1;map->vdr_rpu_id=0;map->mapping_color_space=0;map->mapping_chroma_format_idc=0;map->nlq_method_idc=AV_DOVI_NLQ_NONE;
      for(int k=0;k<3;k++){AVDOVIReshapingCurve*cv=&map->curves[k];cv->num_pivots=2;cv->pivots[0]=0;cv->pivots[1]=1023;cv->mapping_idc[0]=AV_DOVI_MAPPING_POLYNOMIAL;cv->poly_order[0]=1;cv->poly_coef[0][0]=0;cv->poly_coef[0][1]=1LL<<23;}
      col->dm_metadata_id=0;col->scene_refresh_flag=0;
      int yc[9]={9574,0,13802,9574,-1540,-5348,9574,17610,0};int lm[9]={7222,8771,390,2654,12430,1300,0,422,15962};
      for(int k=0;k<9;k++){col->ycc_to_rgb_matrix[k]=(AVRational){yc[k],8192};col->rgb_to_lms_matrix[k]=(AVRational){lm[k],16384};}
      col->ycc_to_rgb_offset[0]=(AVRational){16777216,1<<28};col->ycc_to_rgb_offset[1]=(AVRational){134217728,1<<28};col->ycc_to_rgb_offset[2]=(AVRational){134217728,1<<28};
      col->signal_eotf=65535;col->signal_bit_depth=12;col->signal_color_space=0;col->signal_chroma_format=0;col->signal_full_range_flag=1;col->source_min_pq=62;col->source_max_pq=3696;col->source_diagonal=42;
      AVFrameSideData*sd=av_frame_new_side_data(f,AV_FRAME_DATA_DOVI_METADATA,sz);memcpy(sd->data,m,sz);av_free(m);
      f->pts=n++;f->pkt_dts=AV_NOPTS_VALUE;f->time_base=ex->time_base;
      r=avcodec_send_frame(ex,f);if(r<0)die("send",r);av_frame_unref(f);got=1;
      while(avcodec_receive_packet(ex,q)>=0){av_packet_rescale_ts(q,ex->time_base,os->time_base);q->stream_index=0;av_interleaved_write_frame(oc,q);}
    }
    if(flush)break;
  }
  avcodec_send_frame(ex,0);while(avcodec_receive_packet(ex,q)>=0){av_packet_rescale_ts(q,ex->time_base,os->time_base);q->stream_index=0;av_interleaved_write_frame(oc,q);}
  av_write_trailer(oc);avio_closep(&oc->pb);fprintf(stderr,"frames %ld\n",n);return 0;}
