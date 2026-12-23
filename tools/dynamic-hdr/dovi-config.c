// usage: dovi in out profile level rpu el bl compat
#include <libavformat/avformat.h>
#include <libavutil/dovi_meta.h>
#include <stdlib.h>
int main(int c,char**v){
  AVFormatContext*ic=0,*oc=0; avformat_open_input(&ic,v[1],0,0); avformat_find_stream_info(ic,0);
  avformat_alloc_output_context2(&oc,0,0,v[2]);
  for(int i=0;i<ic->nb_streams;i++){AVStream*s=avformat_new_stream(oc,0);avcodec_parameters_copy(s->codecpar,ic->streams[i]->codecpar);s->codecpar->codec_tag=(c>9&&s->codecpar->codec_type==AVMEDIA_TYPE_VIDEO)?MKTAG(v[9][0],v[9][1],v[9][2],v[9][3]):0;s->time_base=ic->streams[i]->time_base;
    if(s->codecpar->codec_type==AVMEDIA_TYPE_VIDEO){
      AVPacketSideData*sd=av_packet_side_data_new(&s->codecpar->coded_side_data,&s->codecpar->nb_coded_side_data,AV_PKT_DATA_DOVI_CONF,sizeof(AVDOVIDecoderConfigurationRecord),0);
      AVDOVIDecoderConfigurationRecord*r=(void*)sd->data; memset(r,0,sizeof *r);
      r->dv_version_major=1;r->dv_version_minor=0;r->dv_profile=atoi(v[3]);r->dv_level=atoi(v[4]);r->rpu_present_flag=atoi(v[5]);r->el_present_flag=atoi(v[6]);r->bl_present_flag=atoi(v[7]);r->dv_bl_signal_compatibility_id=atoi(v[8]);
    }}
  avio_open(&oc->pb,v[2],AVIO_FLAG_WRITE); AVDictionary*o=0;av_dict_set(&o,"strict","unofficial",0);int r=avformat_write_header(oc,&o); if(r<0){char b[200];av_strerror(r,b,200);fprintf(stderr,"hdr %s\n",b);return 1;}
  AVPacket*p=av_packet_alloc(); while(av_read_frame(ic,p)>=0){AVStream*is=ic->streams[p->stream_index];AVStream*os=oc->streams[p->stream_index];av_packet_rescale_ts(p,is->time_base,os->time_base);av_interleaved_write_frame(oc,p);}
  av_write_trailer(oc);avio_closep(&oc->pb);return 0;}
