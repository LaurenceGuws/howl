#include "howl_vt_native.h"
#include <stdio.h>
#include <string.h>
#define CHECK(x) do { if (!(x)) { fprintf(stderr,"VT C proof line %d: %s\n",__LINE__,#x); failed=__LINE__; goto cleanup; } } while (0)
_Static_assert(sizeof(hvt_config)==16 && _Alignof(hvt_config)==4,"hvt_config layout");
_Static_assert(offsetof(hvt_config,rows)==0,"hvt_config.rows");
_Static_assert(offsetof(hvt_config,columns)==2,"hvt_config.columns");
_Static_assert(offsetof(hvt_config,history_rows)==4,"hvt_config.history_rows");
_Static_assert(offsetof(hvt_config,reserved)==6,"hvt_config.reserved");
_Static_assert(offsetof(hvt_config,cell_width)==8,"hvt_config.cell_width");
_Static_assert(offsetof(hvt_config,cell_height)==12,"hvt_config.cell_height");
_Static_assert(sizeof(hvt_state)==48 && _Alignof(hvt_state)==8,"hvt_state layout");
_Static_assert(offsetof(hvt_state,terminal_revision)==0,"hvt_state.terminal_revision");
_Static_assert(offsetof(hvt_state,content_revision)==8,"hvt_state.content_revision");
_Static_assert(offsetof(hvt_state,history_row_base)==16,"hvt_state.history_row_base");
_Static_assert(offsetof(hvt_state,history_count)==20,"hvt_state.history_count");
_Static_assert(offsetof(hvt_state,history_offset)==24,"hvt_state.history_offset");
_Static_assert(offsetof(hvt_state,cell_width)==28,"hvt_state.cell_width");
_Static_assert(offsetof(hvt_state,cell_height)==32,"hvt_state.cell_height");
_Static_assert(offsetof(hvt_state,rows)==36,"hvt_state.rows");
_Static_assert(offsetof(hvt_state,columns)==38,"hvt_state.columns");
_Static_assert(offsetof(hvt_state,cursor_row)==40,"hvt_state.cursor_row");
_Static_assert(offsetof(hvt_state,cursor_column)==42,"hvt_state.cursor_column");
_Static_assert(offsetof(hvt_state,alternate_screen)==44,"hvt_state.alternate_screen");
_Static_assert(offsetof(hvt_state,cursor_visible)==45,"hvt_state.cursor_visible");
_Static_assert(offsetof(hvt_state,synchronized_output)==46,"hvt_state.synchronized_output");
_Static_assert(offsetof(hvt_state,reserved)==47,"hvt_state.reserved");
_Static_assert(sizeof(hvt_feed_progress)==40 && _Alignof(hvt_feed_progress)==8,"hvt_feed_progress layout");
_Static_assert(offsetof(hvt_feed_progress,terminal_revision)==0,"hvt_feed_progress.terminal_revision");
_Static_assert(offsetof(hvt_feed_progress,content_revision)==8,"hvt_feed_progress.content_revision");
_Static_assert(offsetof(hvt_feed_progress,consumed)==16,"hvt_feed_progress.consumed");
_Static_assert(offsetof(hvt_feed_progress,mutations)==24,"hvt_feed_progress.mutations");
_Static_assert(offsetof(hvt_feed_progress,synchronized_ended)==28,"hvt_feed_progress.synchronized_ended");
_Static_assert(offsetof(hvt_feed_progress,trailing_effect)==29,"hvt_feed_progress.trailing_effect");
_Static_assert(offsetof(hvt_feed_progress,held)==30,"hvt_feed_progress.held");
_Static_assert(offsetof(hvt_feed_progress,reserved)==31,"hvt_feed_progress.reserved");
_Static_assert(offsetof(hvt_feed_progress,input_block)==32,"hvt_feed_progress.input_block");
_Static_assert(sizeof(hvt_animation)==8 && _Alignof(hvt_animation)==4,"hvt_animation layout");
_Static_assert(offsetof(hvt_animation,next_ms)==0,"hvt_animation.next_ms");
_Static_assert(offsetof(hvt_animation,changed)==4,"hvt_animation.changed");
_Static_assert(offsetof(hvt_animation,deadline_present)==5,"hvt_animation.deadline_present");
_Static_assert(offsetof(hvt_animation,reserved)==6,"hvt_animation.reserved");
_Static_assert(HVT_NATIVE_VERSION==2,"HVT_NATIVE_VERSION");
_Static_assert(HVT_MAX_SCREEN_CELLS==1048576,"HVT_MAX_SCREEN_CELLS");
_Static_assert(HVT_MAX_INPUT_BYTES==65536,"HVT_MAX_INPUT_BYTES");
_Static_assert(HVT_INPUT_BUFFER_BYTES==512,"HVT_INPUT_BUFFER_BYTES");
_Static_assert(HVT_PASTE_EXTRA_BYTES==12,"HVT_PASTE_EXTRA_BYTES");
_Static_assert(HVT_MAX_COPY_BYTES==1048576,"HVT_MAX_COPY_BYTES");
_Static_assert(HVT_OK==0,"HVT_OK");
_Static_assert(HVT_INVALID_ARGUMENT==1,"HVT_INVALID_ARGUMENT");
_Static_assert(HVT_VERSION_MISMATCH==2,"HVT_VERSION_MISMATCH");
_Static_assert(HVT_OUT_OF_MEMORY==3,"HVT_OUT_OF_MEMORY");
_Static_assert(HVT_RESOURCE_LIMIT==4,"HVT_RESOURCE_LIMIT");
_Static_assert(HVT_BUFFER_TOO_SMALL==5,"HVT_BUFFER_TOO_SMALL");
_Static_assert(HVT_STALE_REQUEST==6,"HVT_STALE_REQUEST");
_Static_assert(HVT_REPLY_REQUIRED==7,"HVT_REPLY_REQUIRED");
_Static_assert(HVT_CONTEXT_CHANGED==8,"HVT_CONTEXT_CHANGED");
_Static_assert(HVT_REQUEST_MISMATCH==9,"HVT_REQUEST_MISMATCH");
_Static_assert(HVT_INTERNAL==10,"HVT_INTERNAL");
_Static_assert(HVT_MUTATION_CURSOR==1,"HVT_MUTATION_CURSOR");
_Static_assert(HVT_MUTATION_TEXT==2,"HVT_MUTATION_TEXT");
_Static_assert(HVT_MUTATION_VIEWPORT==4,"HVT_MUTATION_VIEWPORT");
_Static_assert(HVT_MUTATION_IMAGES==8,"HVT_MUTATION_IMAGES");
_Static_assert(HVT_MUTATION_MODE==16,"HVT_MUTATION_MODE");
_Static_assert(HVT_MUTATION_TITLE==32,"HVT_MUTATION_TITLE");
_Static_assert(HVT_MUTATION_ICON==64,"HVT_MUTATION_ICON");
_Static_assert(HVT_MUTATION_HISTORY_LOSS==128,"HVT_MUTATION_HISTORY_LOSS");
extern int hvt_cpp_proof(void);
static uint32_t feed_all(hvt_terminal *value,const char *bytes) {
    const size_t length=strlen(bytes);
    size_t offset=0;
    while (offset<length) {
        hvt_feed_progress progress={0};
        const uint32_t status=hvt_feed(value,(const uint8_t *)bytes+offset,length-offset,17,&progress);
        if (status!=HVT_OK) return status;
        if (progress.input_block == HVT_INPUT_OUT_OF_MEMORY) return HVT_OUT_OF_MEMORY;
        if (progress.input_block == HVT_INPUT_SCALAR_CAPACITY ||
            progress.input_block == HVT_INPUT_HISTORY_CAPACITY ||
            progress.input_block == HVT_INPUT_REPLY_LIMIT) return HVT_RESOURCE_LIMIT;
        if (!progress.consumed || progress.consumed>length-offset) return HVT_INTERNAL;
        offset+=progress.consumed;
    }
    return HVT_OK;
}
static uint32_t drain(hvt_terminal *value) {
    uint8_t bytes[65536];
    size_t count=0;
    uint32_t status=hvt_copy_replies(value,bytes,sizeof bytes,&count);
    return status==HVT_OK ? hvt_consume_replies(value,count) : status;
}

static int graphics_reply_pressure_proof(void) {
    int failed=0;
    hvt_terminal *value=NULL;
    const hvt_config config={2,8,4,0,8,16};
    hvt_feed_progress progress={0};
    hvt_graphics manifest={0};
    hvt_image images[1];
    hvt_image_placement placements[1];
    hvt_state before={0},after={0};
    size_t count=0;
    uint8_t bytes[65536];
    const char final[]="\033_Gm=0;BA==\033\\";
    const char ack[]="\033_Gi=71,p=3;OK\033\\";
    const char query[]="\033_Ga=q,i=19,e=T,f=32,S=4;\033\\";
    const char features[]="\033_Gi=19,e=T,f=32,S=4;OK\033\\";
    const char unaddressed[]="\033_Ga=q,I=19,s=1,v=1;AQIDBA==\033\\";
    CHECK(hvt_create(HVT_NATIVE_VERSION,&config,&value)==HVT_OK);
    CHECK(feed_all(value,"\033_Ga=T,i=71,p=3,s=1,v=1,C=1,m=1;AQID\033\\")==HVT_OK);
    for (size_t n=0;n<sizeof bytes/4;++n) CHECK(feed_all(value,"\033[5n")==HVT_OK);
    CHECK(hvt_observe(value,0,&before)==HVT_OK);
    /* Invalid unaddressed probes neither reserve reply space nor interrupt
       the existing upload, even with the entire reply queue occupied. */
    CHECK(hvt_feed(value,(const uint8_t *)unaddressed,sizeof unaddressed-1,17,&progress)==HVT_OK);
    CHECK(progress.input_block==HVT_INPUT_READY && progress.consumed==sizeof unaddressed-1 && !progress.mutations);
    CHECK(hvt_observe(value,0,&after)==HVT_OK && memcmp(&before,&after,sizeof before)==0);
    CHECK(hvt_feed(value,(const uint8_t *)final,sizeof final-1,17,&progress)==HVT_OK);
    CHECK(progress.input_block==HVT_INPUT_REPLY_LIMIT && progress.consumed==sizeof final-1 && !progress.mutations);
    CHECK(hvt_observe(value,0,&after)==HVT_OK && memcmp(&before,&after,sizeof before)==0);
    CHECK(hvt_feed(value,NULL,0,17,&progress)==HVT_OK && progress.input_block==HVT_INPUT_REPLY_LIMIT && !progress.consumed);
    CHECK(hvt_resize(value,3,8,8,16)==HVT_BUSY);
    CHECK(hvt_copy_graphics(value,0,NULL,0,NULL,0,&manifest)==HVT_OK && !manifest.image_count);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && count==sizeof bytes);
    for (size_t n=0;n<sizeof bytes;n+=4) CHECK(memcmp(bytes+n,"\033[0n",4)==0);
    CHECK(hvt_consume_replies(value,count)==HVT_OK);
    CHECK(hvt_feed(value,NULL,0,17,&progress)==HVT_OK && progress.input_block==HVT_INPUT_READY && !progress.consumed);
    CHECK((progress.mutations&HVT_MUTATION_IMAGES)!=0);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && count==sizeof ack-1 && memcmp(bytes,ack,count)==0);
    CHECK(hvt_copy_graphics(value,0,images,1,placements,1,&manifest)==HVT_OK && manifest.image_count==1 && manifest.placement_count==1);
    CHECK(hvt_consume_replies(value,count)==HVT_OK);
    CHECK(hvt_feed(value,NULL,0,17,&progress)==HVT_OK && !progress.consumed && !progress.mutations);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && !count);

    /* A feature query reserves its exact response, not ordinary 96-byte
       headroom, and may complete a service prefix without new input bytes. */
    for (size_t n=0;n<sizeof bytes/4;++n) CHECK(feed_all(value,"\033[5n")==HVT_OK);
    const uint64_t graphic_revision=manifest.graphics_revision;
    CHECK(hvt_feed(value,(const uint8_t *)query,sizeof query-1,17,&progress)==HVT_OK && progress.input_block==HVT_INPUT_REPLY_LIMIT && progress.consumed==sizeof query-1);
    CHECK(hvt_consume_replies(value,sizeof features-2)==HVT_OK);
    CHECK(hvt_feed(value,NULL,0,17,&progress)==HVT_OK && progress.input_block==HVT_INPUT_REPLY_LIMIT && !progress.consumed);
    CHECK(hvt_consume_replies(value,1)==HVT_OK);
    CHECK(hvt_feed(value,NULL,0,17,&progress)==HVT_OK && progress.input_block==HVT_INPUT_READY && !progress.consumed);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && count==sizeof bytes && memcmp(bytes+count-(sizeof features-1),features,sizeof features-1)==0);
    CHECK(hvt_copy_graphics(value,0,images,1,placements,1,&manifest)==HVT_OK && manifest.graphics_revision==graphic_revision && manifest.image_count==1);
    /* RIS discards pending work instead of replying after reset. */
    CHECK(hvt_feed(value,(const uint8_t *)query,sizeof query-1,17,&progress)==HVT_OK && progress.input_block==HVT_INPUT_REPLY_LIMIT);
    CHECK(hvt_reset(value)==HVT_OK);
    CHECK(hvt_consume_replies(value,sizeof bytes)==HVT_OK);
    CHECK(hvt_feed(value,NULL,0,17,&progress)==HVT_OK && progress.input_block==HVT_INPUT_READY && !progress.consumed && !progress.mutations);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && !count);
    CHECK(feed_all(value,query)==HVT_OK);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && count==sizeof features-1 && memcmp(bytes,features,count)==0);
cleanup:
    hvt_release(&value);
    return failed;
}

static int graphics_proof(void) {
    int failed=0;
    hvt_terminal *value=NULL;
    const hvt_config config={2,8,4,0,8,16};
    hvt_graphics manifest={0},zero={0};
    hvt_image images[2];
    hvt_image_placement placements[2];
    uint8_t pixels[5]={0xa5,0xa5,0xa5,0xa5,0xa5};
    size_t required=99;
    memset(images,0xa5,sizeof images);memset(placements,0xa5,sizeof placements);
    CHECK(hvt_copy_graphics(NULL,0,NULL,0,NULL,0,&manifest)==HVT_INVALID_ARGUMENT && memcmp(&manifest,&zero,sizeof zero)==0);
    CHECK(hvt_copy_graphics(NULL,0,NULL,0,NULL,0,NULL)==HVT_INVALID_ARGUMENT);
    CHECK(hvt_create(HVT_NATIVE_VERSION,&config,&value)==HVT_OK);
    CHECK(hvt_copy_graphics(value,0,NULL,0,NULL,0,&manifest)==HVT_OK && !manifest.image_count && !manifest.placement_count);
    CHECK(feed_all(value,"\033_Ga=T,f=32,s=1,v=1,i=7,C=1,q=2;AQIDBA==\033\\")==HVT_OK);
    CHECK(hvt_copy_graphics(value,0,NULL,0,placements,2,&manifest)==HVT_BUFFER_TOO_SMALL && manifest.image_count==1 && manifest.placement_count==1);
    for (size_t n=0;n<sizeof placements;++n) CHECK(((const uint8_t *)placements)[n]==0xa5);
    CHECK(hvt_copy_graphics(value,0,images,2,NULL,0,&manifest)==HVT_BUFFER_TOO_SMALL && manifest.image_count==1 && manifest.placement_count==1);
    for (size_t n=0;n<sizeof images;++n) CHECK(((const uint8_t *)images)[n]==0xa5);
    CHECK(hvt_copy_graphics(value,0,images,2,placements,2,&manifest)==HVT_OK && manifest.rows==2 && manifest.columns==8);
    CHECK(images[0].image_id && images[0].generation && images[0].width==1 && images[0].height==1 && images[0].byte_count==4);
    CHECK(placements[0].image_id==images[0].image_id && placements[0].row==0 && placements[0].column==0 && !placements[0].reserved);
    for (size_t n=0;n<sizeof images[1];++n) CHECK(((const uint8_t *)&images[1])[n]==0xa5);
    for (size_t n=0;n<sizeof placements[1];++n) CHECK(((const uint8_t *)&placements[1])[n]==0xa5);
    CHECK(hvt_copy_image_pixels(value,manifest.terminal_revision,images[0].image_id,images[0].generation,NULL,0,&required)==HVT_BUFFER_TOO_SMALL && required==4);
    CHECK(hvt_copy_image_pixels(value,manifest.terminal_revision,images[0].image_id,images[0].generation,pixels,3,&required)==HVT_BUFFER_TOO_SMALL && required==4 && pixels[0]==0xa5);
    CHECK(hvt_copy_image_pixels(value,manifest.terminal_revision,images[0].image_id,images[0].generation,pixels,sizeof pixels,&required)==HVT_OK && required==4 && memcmp(pixels,"\1\2\3\4",4)==0 && pixels[4]==0xa5);
    CHECK(hvt_copy_image_pixels(value,manifest.terminal_revision,images[0].image_id,images[0].generation,pixels,HVT_MAX_IMAGE_BYTES+1u,&required)==HVT_RESOURCE_LIMIT && required==0);
    CHECK(hvt_copy_image_pixels(value,manifest.terminal_revision,images[0].image_id,images[0].generation,NULL,1,&required)==HVT_INVALID_ARGUMENT && required==0);
    CHECK(hvt_copy_graphics(value,0,images,HVT_MAX_IMAGES+1u,placements,2,&manifest)==HVT_RESOURCE_LIMIT && memcmp(&manifest,&zero,sizeof zero)==0);
    CHECK(hvt_copy_graphics(value,0,images,2,placements,2,&manifest)==HVT_OK);
    CHECK(hvt_copy_image_pixels(value,manifest.terminal_revision,images[0].image_id,images[0].generation,(uint8_t *)(uintptr_t)(UINTPTR_MAX-1u),4,&required)==HVT_INVALID_ARGUMENT && required==0);
    CHECK(hvt_copy_graphics(value,0,(hvt_image *)(uintptr_t)(UINTPTR_MAX-7u),1,placements,2,&zero)==HVT_INVALID_ARGUMENT);
    CHECK(feed_all(value,"A")==HVT_OK);
    CHECK(hvt_copy_image_pixels(value,manifest.terminal_revision,images[0].image_id,images[0].generation,pixels,sizeof pixels,&required)==HVT_CONTEXT_CHANGED && required==0 && pixels[0]==1);
    hvt_release(&value);
    CHECK(!value && images[0].byte_count==4 && memcmp(pixels,"\1\2\3\4",4)==0);
cleanup:
    hvt_release(&value);
    return failed;
}


static int output_proof(void) {
    int failed=0;
    hvt_terminal *value=NULL;
    hvt_output *result=NULL,*peer=NULL;
    const hvt_config config={2,8,3,0,8,16};
    hvt_output_view view={0},zero={0};
    CHECK(hvt_output_open(0,NULL,0,0,0,NULL)==HVT_VERSION_MISMATCH);
    CHECK(hvt_output_read(NULL,&view)==HVT_INVALID_ARGUMENT && memcmp(&view,&zero,sizeof zero)==0);
    CHECK(hvt_output_read(NULL,NULL)==HVT_INVALID_ARGUMENT);
    CHECK(hvt_create(HVT_NATIVE_VERSION,&config,&value)==HVT_OK);
    CHECK(hvt_output_open(HVT_NATIVE_VERSION,value,0,0,1,&result)==HVT_INVALID_ARGUMENT && !result);
    CHECK(hvt_output_open(HVT_NATIVE_VERSION,value,0,1,0,&result)==HVT_INVALID_ARGUMENT && !result);
    CHECK(hvt_output_open(HVT_NATIVE_VERSION,value,0,1,HVT_MAX_COPY_BYTES+1u,&result)==HVT_INVALID_ARGUMENT && !result);
    CHECK(hvt_output_open(HVT_NATIVE_VERSION,NULL,0,1,1,&result)==HVT_INVALID_ARGUMENT && !result);
    CHECK(hvt_output_open(HVT_NATIVE_VERSION,value,0,1,1,NULL)==HVT_INVALID_ARGUMENT);
    CHECK(hvt_output_open(HVT_NATIVE_VERSION,value,0,1,1,&result)==HVT_OK && result);
    hvt_output *saved=result;
    CHECK(hvt_output_open(HVT_NATIVE_VERSION,value,0,1,1,&result)==HVT_INVALID_ARGUMENT && result==saved);
    CHECK(hvt_output_read(result,&view)==HVT_OK && view.kind==HVT_OUTPUT_DATA && !view.text && !view.open_line && !view.losses && view.oldest==1 && !view.cursor && !view.newest);
    hvt_output_release(&result);CHECK(!result);
    CHECK(feed_all(value,"one\r\ntwo\r\nopen")==HVT_OK);
    CHECK(hvt_output_open(HVT_NATIVE_VERSION,value,0,4,64,&result)==HVT_OK);
    CHECK(hvt_output_read(result,&view)==HVT_OK && view.kind==HVT_OUTPUT_DATA && view.line_count==2 && view.cursor==2 && view.newest==2 && !view.more && !view.open_line_omitted && !view.reported_id);
    CHECK(view.text_len==7 && memcmp(view.text,"one\ntwo",7)==0 && view.open_line_len==4 && memcmp(view.open_line,"open",4)==0 && !view.losses && !view.loss_count);
    for (size_t n=0;n<sizeof view.reserved;++n) CHECK(!view.reserved[n]);
    CHECK(hvt_output_open(HVT_NATIVE_VERSION,value,0,4,2,&peer)==HVT_OK);
    hvt_output_view other={0};
    CHECK(hvt_output_read(peer,&other)==HVT_OK && other.kind==HVT_OUTPUT_LINE_TOO_LONG && other.reported_id==1 && !other.text && !other.open_line && !other.losses);
    hvt_output_release(&peer);
    CHECK(hvt_output_open(HVT_NATIVE_VERSION,value,2,4,3,&peer)==HVT_OK);
    CHECK(hvt_output_read(peer,&other)==HVT_OK && other.kind==HVT_OUTPUT_OPEN_LINE_TOO_LONG && !other.reported_id);
    hvt_output_release(&peer);
    CHECK(hvt_output_open(HVT_NATIVE_VERSION,value,999,4,64,&peer)==HVT_OK);
    CHECK(hvt_output_read(peer,&other)==HVT_OK && other.kind==HVT_OUTPUT_CURSOR_AHEAD && other.reported_id==2);
    hvt_output_release(&peer);
    CHECK(feed_all(value,"\r\nfour\r\nfive\r\nsix")==HVT_OK);
    CHECK(hvt_output_open(HVT_NATIVE_VERSION,value,0,4,64,&peer)==HVT_OK);
    CHECK(hvt_output_read(peer,&other)==HVT_OK && other.kind==HVT_OUTPUT_CURSOR_STALE && other.reported_id>1);
    hvt_output_release(&peer);
    CHECK(memcmp(view.text,"one\ntwo",7)==0 && memcmp(view.open_line,"open",4)==0);
    hvt_release(&value);
    CHECK(hvt_output_read(result,&other)==HVT_OK && other.text==view.text && other.open_line==view.open_line && memcmp(other.text,"one\ntwo",7)==0 && memcmp(other.open_line,"open",4)==0);

    const hvt_config wide={2,65535,32,0,8,16};
    CHECK(hvt_create(HVT_NATIVE_VERSION,&wide,&value)==HVT_OK);
    char chunk[HVT_MAX_INPUT_BYTES+1u];memset(chunk,'x',sizeof chunk-1u);chunk[sizeof chunk-1u]=0;
    const size_t chunks=HVT_MAX_COPY_BYTES/HVT_MAX_INPUT_BYTES+1u;
    for (size_t n=0;n<chunks;++n) CHECK(feed_all(value,chunk)==HVT_OK);
    CHECK(feed_all(value,"\r\nok\r\nnext")==HVT_OK);
    CHECK(hvt_output_open(HVT_NATIVE_VERSION,value,0,4,64,&peer)==HVT_OK);
    CHECK(hvt_output_read(peer,&other)==HVT_OK && other.kind==HVT_OUTPUT_DATA && other.loss_count==1 && other.line_count==1 && other.cursor==2);
    CHECK(other.losses && other.losses[0].id==1 && other.losses[0].byte_count==chunks*HVT_MAX_INPUT_BYTES && other.losses[0].reason==HVT_OUTPUT_LOSS_LINE_TOO_LONG);
    for (size_t n=0;n<sizeof other.losses[0].reserved;++n) CHECK(!other.losses[0].reserved[n]);
    hvt_release(&value);
    CHECK(hvt_output_read(peer,&other)==HVT_OK && other.losses[0].byte_count==chunks*HVT_MAX_INPUT_BYTES && other.text_len==2 && memcmp(other.text,"ok",2)==0);

cleanup:
    hvt_release(&value);
    hvt_output_release(&peer);
    hvt_output_release(&result);
    hvt_output_release(&result);
    hvt_output_release(NULL);
    return failed;
}

/* The native status contract is opt-in, has typed fields and a borrowed-to-
 * owned complete payload copy, and leaves all pre-existing v2 layouts intact. */
static int program_status_proof(void) {
    int failed=0;
    hvt_terminal *value=NULL;
    const hvt_config config={2,8,4,0,8,16};
    const char *query="\033]7501;?\033\\";
    const char *reply="\033]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\033\\";
    const char *body="state=blocked:id=task/child:kind=auth:progress=42:title=UGxhbg==:msg=QXBwbHk=:app=builder";
    char wire[192];
    uint8_t bytes[256];
    hvt_request current={0};
    size_t required=0;
    CHECK(hvt_create(HVT_NATIVE_VERSION,&config,&value)==HVT_OK);
    CHECK(hvt_set_program_status_consumer(NULL,1)==HVT_INVALID_ARGUMENT);
    CHECK(hvt_set_program_status_consumer(value,2)==HVT_INVALID_ARGUMENT);
    CHECK(feed_all(value,query)==HVT_OK);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&required)==HVT_OK && !required);
    CHECK(hvt_request_head(value,&current)==HVT_OK && current.kind==HVT_REQUEST_NONE);

    CHECK(hvt_set_program_status_consumer(value,1)==HVT_OK);
    CHECK(feed_all(value,query)==HVT_OK);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&required)==HVT_OK
        && required==strlen(reply) && memcmp(bytes,reply,required)==0);
    CHECK(hvt_consume_replies(value,required)==HVT_OK);

    CHECK(snprintf(wire,sizeof wire,"\033]7501;%s\033\\",body)>0);
    CHECK(feed_all(value,wire)==HVT_OK);
    CHECK(hvt_request_head(value,&current)==HVT_OK
        && current.kind==HVT_REQUEST_PROGRAM_STATUS && !current.reply_required);
    CHECK(current.data.program_status.action==HVT_PROGRAM_STATUS_REPORT);
    CHECK(current.data.program_status.state==HVT_PROGRAM_STATE_BLOCKED);
    CHECK(current.data.program_status.kind==HVT_PROGRAM_KIND_AUTH);
    CHECK(current.data.program_status.has_progress==1 && current.data.program_status.progress==42);
    CHECK(current.payload_len==strlen(body));
    for (size_t i=0;i<sizeof current.data.program_status.reserved;++i)
        CHECK(!current.data.program_status.reserved[i]);
    const uint64_t occurrence=current.occurrence_id;
    memset(bytes,0xa5,sizeof bytes);
    CHECK(hvt_copy_request_payload(value,occurrence+1,bytes,sizeof bytes,&required)==HVT_STALE_REQUEST
        && required==0 && bytes[0]==0xa5);
    CHECK(hvt_copy_request_payload(value,occurrence,bytes,strlen(body)-1,&required)==HVT_BUFFER_TOO_SMALL
        && required==strlen(body) && bytes[0]==0xa5);
    CHECK(hvt_copy_request_payload(value,occurrence,bytes,sizeof bytes,&required)==HVT_OK
        && required==strlen(body) && memcmp(bytes,body,required)==0);
    const hvt_request_program_status report=current.data.program_status;
    CHECK(report.id_len==strlen("task/child") && report.id_offset+report.id_len<=required
        && memcmp(bytes+report.id_offset,"task/child",report.id_len)==0);
    CHECK(report.title_len==strlen("UGxhbg==") && report.title_offset+report.title_len<=required
        && memcmp(bytes+report.title_offset,"UGxhbg==",report.title_len)==0);
    CHECK(report.msg_len==strlen("QXBwbHk=") && report.msg_offset+report.msg_len<=required
        && memcmp(bytes+report.msg_offset,"QXBwbHk=",report.msg_len)==0);
    CHECK(report.app_len==strlen("builder") && report.app_offset+report.app_len<=required
        && memcmp(bytes+report.app_offset,"builder",report.app_len)==0);
    CHECK(hvt_consume_request(value,occurrence+1)==HVT_STALE_REQUEST);
    CHECK(hvt_consume_request(value,occurrence)==HVT_OK);
    CHECK(hvt_consume_request(value,occurrence)==HVT_STALE_REQUEST);

    CHECK(feed_all(value,"\033]7501;state=working:title=QQ==:title=:msg= \007")==HVT_OK);
    CHECK(hvt_request_head(value,&current)==HVT_OK && current.kind==HVT_REQUEST_PROGRAM_STATUS
        && current.data.program_status.title_len==0 && current.data.program_status.title_offset>0
        && current.data.program_status.msg_len==0 && current.data.program_status.msg_offset>0
        && current.data.program_status.title_offset<=current.payload_len
        && current.data.program_status.msg_offset<=current.payload_len);
    CHECK(hvt_consume_request(value,current.occurrence_id)==HVT_OK);
    CHECK(feed_all(value,"\033]7501;state=working\007")==HVT_OK);
    CHECK(hvt_request_head(value,&current)==HVT_OK && current.kind==HVT_REQUEST_PROGRAM_STATUS
        && !current.data.program_status.title_len && !current.data.program_status.title_offset
        && !current.data.program_status.msg_len && !current.data.program_status.msg_offset);
    CHECK(hvt_consume_request(value,current.occurrence_id)==HVT_OK);

    CHECK(feed_all(value,"\033]7501;state=clear:id=task\033\\")==HVT_OK);
    CHECK(hvt_request_head(value,&current)==HVT_OK && current.kind==HVT_REQUEST_PROGRAM_STATUS
        && current.data.program_status.action==HVT_PROGRAM_STATUS_CLEAR
        && current.data.program_status.state==HVT_PROGRAM_STATE_NONE
        && current.data.program_status.id_len==4
        && !current.data.program_status.title_len && !current.data.program_status.msg_len);
    CHECK(hvt_consume_request(value,current.occurrence_id)==HVT_OK);

    CHECK(feed_all(value,"\033]7501;process-exited\033\\")==HVT_OK);
    CHECK(hvt_request_head(value,&current)==HVT_OK && current.kind==HVT_REQUEST_NONE);

    CHECK(feed_all(value,"\033]133;A\007\033]133;B\007")==HVT_OK);
    CHECK(hvt_request_head(value,&current)==HVT_OK && current.kind==HVT_REQUEST_PROGRAM_STATUS
        && current.data.program_status.action==HVT_PROGRAM_STATUS_PROMPT_STARTED
        && !current.reply_required && !current.data.program_status.id_len);
    CHECK(hvt_copy_request_payload(value,current.occurrence_id,bytes,sizeof bytes,&required)==HVT_OK
        && required==0);
    CHECK(hvt_consume_request(value,current.occurrence_id)==HVT_OK);

    CHECK(feed_all(value,"\033]7501;state=working:id=prior\033\\")==HVT_OK);
    CHECK(hvt_request_head(value,&current)==HVT_OK && current.kind==HVT_REQUEST_PROGRAM_STATUS);
    const uint64_t reset=current.data.program_status.reset_generation;
    const uint64_t prior_id=current.occurrence_id;
    CHECK(hvt_reset(value)==HVT_OK);
    CHECK(hvt_request_head(value,&current)==HVT_OK
        && current.occurrence_id==prior_id
        && current.data.program_status.reset_generation==reset);
    CHECK(hvt_consume_request(value,prior_id)==HVT_OK);
    CHECK(feed_all(value,"\033]7501;state=working:id=after\033\\")==HVT_OK);
    CHECK(hvt_request_head(value,&current)==HVT_OK
        && current.kind==HVT_REQUEST_PROGRAM_STATUS
        && current.data.program_status.reset_generation>reset);
    CHECK(hvt_set_program_status_consumer(value,0)==HVT_OK);
    CHECK(hvt_consume_request(value,current.occurrence_id)==HVT_OK);
    CHECK(feed_all(value,query)==HVT_OK);
    CHECK(hvt_request_head(value,&current)==HVT_OK && current.kind==HVT_REQUEST_NONE);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&required)==HVT_OK && required==0);
cleanup:
    hvt_release(&value);
    return failed;
}

static int functional_key_proof(void) {
    int failed=0;
    hvt_terminal *value=NULL;
    const hvt_config config={2,8,4,0,8,16};
    uint8_t bytes[HVT_INPUT_BUFFER_BYTES+1];
    size_t count=0;
    const struct { uint8_t key, action, mods; const char *wire; } cases[]={
        {HVT_KEY_F35,HVT_PRESS,0,"\033[57398u"},
        {HVT_KEY_MEDIA_REVERSE,HVT_REPEAT,HVT_CONTROL,"\033[57431;5:2u"},
        {HVT_KEY_KEYPAD_BEGIN,HVT_RELEASE,0,"\033[1;1:3E"},
        {HVT_KEY_KEYPAD_LEFT,HVT_PRESS,HVT_NUM_LOCK,"\033[57417;129u"},
        {HVT_KEY_ISO_LEVEL5_SHIFT,HVT_RELEASE,0,"\033[57454;1:3u"}
    };
    CHECK(hvt_create(HVT_NATIVE_VERSION,&config,&value)==HVT_OK);
    CHECK(feed_all(value,"\033[=31u")==HVT_OK);
    for(size_t i=0;i<sizeof cases/sizeof cases[0];++i) {
        memset(bytes,0xa5,sizeof bytes);
        CHECK(hvt_encode_named_key(value,cases[i].key,cases[i].action,cases[i].mods,bytes,sizeof bytes,&count)==HVT_OK);
        CHECK(count==strlen(cases[i].wire) && memcmp(bytes,cases[i].wire,count)==0 && bytes[count]==0xa5);
    }
    for(unsigned tag=1;tag<=111;++tag) {
        CHECK(hvt_encode_named_key(value,(uint8_t)tag,HVT_PRESS,0,bytes,sizeof bytes,&count)==HVT_OK && count!=0);
    }
    CHECK(hvt_encode_named_key(value,112,HVT_PRESS,0,bytes,sizeof bytes,&count)==HVT_INVALID_ARGUMENT && !count);
    CHECK(hvt_encode_named_key(value,255,HVT_PRESS,0,bytes,sizeof bytes,&count)==HVT_INVALID_ARGUMENT && !count);
cleanup:
    hvt_release(&value);
    return failed;
}


static int kitty_clipboard_proof(void) {
    int failed=0;
    hvt_terminal *value=NULL;
    hvt_kitty_write_data *moved=NULL,*second=NULL;
    hvt_kitty_read_stream *stream=NULL;
    const hvt_config config={2,8,4,0,8,16};
    hvt_request request={0};
    hvt_kitty_read_info info={0},zero_info={0};
    hvt_kitty_write_info prepared={0},owned={0};
    hvt_kitty_representation entry={0},alias={0};
    hvt_state before={0},after={0};
    uint8_t location=0,progress=0;
    size_t count=0,remaining=0;
    uint64_t generation=0,old_generation=0,id=0,epoch=0,old_epoch=0;
    static uint8_t wire[HVT_KITTY_STREAM_WINDOW+1],payload[65537],expected[100000];
    const uint8_t binary[]={0,255};
    const uint8_t secret[]="0123456789abcdef0123456789abcdef";
    const hvt_kitty_span names[]={ {(const uint8_t *)"a",1},{(const uint8_t *)"b",1} };
    const hvt_kitty_representation a={ {(const uint8_t *)"a",1},{binary,1} };
    const hvt_kitty_representation b={ {(const uint8_t *)"b",1},{binary+1,1} };
    const hvt_kitty_representation end_a={ {(const uint8_t *)"a",1},{NULL,0} };
    const hvt_kitty_representation small[]={a,b};
    const uint8_t digest_abc[]={0xba,0x78,0x16,0xbf,0x8f,0x01,0xcf,0xea,0x41,0x41,0x40,0xde,0x5d,0xae,0x22,0x23,0xb0,0x03,0x61,0xa3,0x96,0x17,0x7a,0x9c,0xb4,0x10,0xff,0x61,0xf2,0x00,0x15,0xad};
    const char *prefix="\033]5522;type=read:status=DATA:id=route:mime=YQ==;";
    const char *done="\033]5522;type=read:status=DONE:id=route\033\\";
    const char *opened="\033]5522;type=read:status=OK:loc=primary:id=route\033\\";
    const char *image="\033]5522;type=read:status=DATA:id=route:mime=Yg==;AP8=\033\\";
    size_t expected_len=0,offset=0;
#define HEAD(packet) do { CHECK(feed_all(value,packet)==HVT_OK); CHECK(hvt_request_head(value,&request)==HVT_OK && request.kind==HVT_REQUEST_CLIPBOARD && request.data.clipboard.protocol==HVT_CLIPBOARD_KITTY_5522); id=request.occurrence_id; } while (0)
#define REPLIES(text) do { const char *want=(text); CHECK(hvt_copy_replies(value,wire,sizeof wire-1,&count)==HVT_OK && count==strlen(want) && memcmp(wire,want,count)==0); CHECK(hvt_consume_replies(value,count)==HVT_OK); } while (0)
    CHECK(hvt_create(HVT_NATIVE_VERSION,&config,&value)==HVT_OK);
    CHECK(hvt_paste_event_generation(value,&generation)==HVT_OK && !generation);
    CHECK(hvt_set_paste_event_consumer(value,2)==HVT_INVALID_ARGUMENT);
    CHECK(feed_all(value,"\033[?5522h\033[?5522$p")==HVT_OK);
    REPLIES("\033[?5522;0$y");
    CHECK(hvt_set_paste_event_consumer(value,1)==HVT_OK);
    CHECK(feed_all(value,"\033[?5522$p")==HVT_OK);
    REPLIES("\033[?5522;1$y");
    CHECK(hvt_paste_event_generation(value,&generation)==HVT_OK && generation);
    old_generation=generation;
    memset(wire,0xa5,sizeof wire);
    CHECK(hvt_encode_kitty_paste(value,generation,HVT_KITTY_PRIMARY,names,2,secret,sizeof secret-1,wire,1,&count)==HVT_BUFFER_TOO_SMALL && count>1 && wire[0]==0xa5);
    CHECK(hvt_encode_kitty_paste(value,generation,HVT_KITTY_PRIMARY,names,2,secret,sizeof secret-2,wire,sizeof wire,&count)==HVT_INVALID_ARGUMENT && !count && wire[0]==0xa5);
    CHECK(hvt_encode_kitty_paste(value,generation,HVT_KITTY_PRIMARY,names,2,secret,sizeof secret-1,wire,sizeof wire,&count)==HVT_OK);
    const char paste[]="\033]5522;type=read:status=OK:loc=primary:pw=MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=\033\\"
        "\033]5522;type=read:status=DATA:mime=Lg==:pw=MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=;YSBiCg==\033\\"
        "\033]5522;type=read:status=DONE:pw=MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=\033\\";
    CHECK(count==sizeof paste-1 && memcmp(wire,paste,count)==0 && wire[count]==0xa5);
    CHECK(feed_all(value,"\033[?5522l\033[?5522h")==HVT_OK);
    CHECK(hvt_paste_event_generation(value,&generation)==HVT_OK && generation && generation!=old_generation);
    CHECK(hvt_encode_kitty_paste(value,old_generation,HVT_KITTY_PRIMARY,names,2,secret,sizeof secret-1,wire,sizeof wire,&count)==HVT_CONTEXT_CHANGED && !count);
    CHECK(hvt_set_paste_event_consumer(value,0)==HVT_OK && hvt_paste_event_generation(value,&generation)==HVT_OK && !generation);

    HEAD("\033]5522;type=read:loc=primary:id=a/b+:name=YQ==:pw=YWJj;YSBi\007");
    CHECK(hvt_observe(value,0,&before)==HVT_OK);
    memset(wire,0xa5,sizeof wire); memset(&info,0xa5,sizeof info);
    CHECK(hvt_kitty_read_inspect(value,id,NULL,wire,2,&count)==HVT_INVALID_ARGUMENT && !count);
    CHECK(hvt_kitty_read_inspect(value,id,&info,wire,2,&count)==HVT_BUFFER_TOO_SMALL && count==3 && wire[0]==0xa5 && memcmp(&info,&zero_info,sizeof info)==0);
    CHECK(hvt_kitty_read_inspect(value,id+1,&info,wire,sizeof wire,&count)==HVT_STALE_REQUEST && !count && wire[0]==0xa5);
    CHECK(hvt_kitty_read_inspect(value,id,&info,wire,sizeof wire,&count)==HVT_OK && count==3 && memcmp(wire,"a b",3)==0 && wire[3]==0xa5);
    CHECK(info.location==HVT_KITTY_PRIMARY && info.routing_bytes==4 && info.fits_snapshot && info.password_present && !info.reserved && memcmp(info.password_digest,digest_abc,32)==0);
    CHECK(hvt_kitty_write_inspect(value,id,&location)==HVT_REQUEST_MISMATCH && !location);
    CHECK(hvt_kitty_read_begin(value,id,HVT_KITTY_CLIPBOARD)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_kitty_read_begin(value,id,255)==HVT_INVALID_ARGUMENT);
    CHECK(hvt_kitty_read_data(value,id,&a,1)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_observe(value,0,&after)==HVT_OK && memcmp(&before,&after,sizeof before)==0);
    CHECK(hvt_kitty_read_begin(value,id,HVT_KITTY_PRIMARY)==HVT_OK);
    CHECK(hvt_consume_request(value,id)==HVT_REPLY_REQUIRED && hvt_kitty_decline(value,id)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_kitty_read_status(value,id,HVT_KITTY_EBUSY)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_kitty_read_data(value,id,&a,2)==HVT_INVALID_ARGUMENT);
    CHECK(hvt_kitty_read_data(value,id,&a,0)==HVT_OK);
    CHECK(hvt_kitty_read_data(value,id,&b,1)==HVT_REQUEST_MISMATCH && hvt_kitty_read_status(value,id,HVT_KITTY_DONE)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_kitty_read_data(value,id,&end_a,1)==HVT_OK);
    CHECK(hvt_kitty_read_data(value,id,&b,1)==HVT_OK);
    CHECK(hvt_kitty_read_status(value,id,HVT_KITTY_DONE)==HVT_OK);
    REPLIES("\033]5522;type=read:status=OK:loc=primary:id=ab+\033\\"
        "\033]5522;type=read:status=DATA:id=ab+:mime=YQ==;AA==\033\\"
        "\033]5522;type=read:status=DATA:id=ab+:mime=YQ==\033\\"
        "\033]5522;type=read:status=DATA:id=ab+:mime=Yg==;/w==\033\\"
        "\033]5522;type=read:status=DONE:id=ab+\033\\");
    CHECK(hvt_kitty_read_status(value,id,HVT_KITTY_DONE)==HVT_STALE_REQUEST);

    HEAD("\033]5522;type=read;Lg==\007");
    CHECK(hvt_kitty_read_begin(value,id,HVT_KITTY_CLIPBOARD)==HVT_OK);
    CHECK(hvt_kitty_read_list(value,id,NULL,0,0)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_kitty_read_list(value,id,names,1,0)==HVT_OK && hvt_kitty_read_status(value,id,HVT_KITTY_DONE)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_kitty_read_list(value,id,names+1,1,1)==HVT_OK && hvt_kitty_read_status(value,id,HVT_KITTY_DONE)==HVT_OK);
    REPLIES("\033]5522;type=read:status=OK\033\\\033]5522;type=read:status=DATA:mime=Lg==;YQo=\033\\\033]5522;type=read:status=DATA:mime=Lg==;Ygo=\033\\\033]5522;type=read:status=DONE\033\\");
    HEAD("\033]5522;type=read:loc=primary;Lg==\007");
    CHECK(hvt_kitty_read_inventory(value,id,HVT_KITTY_PRIMARY,NULL,1)==HVT_INVALID_ARGUMENT);
    CHECK(hvt_kitty_read_inventory(value,id,HVT_KITTY_PRIMARY,names,HVT_KITTY_NAMES+1u)==HVT_RESOURCE_LIMIT);
    CHECK(hvt_kitty_read_inventory(value,id,HVT_KITTY_PRIMARY,names,2)==HVT_OK);
    REPLIES("\033]5522;type=read:status=OK:loc=primary\033\\\033]5522;type=read:status=DATA:mime=Lg==;YSBiCg==\033\\\033]5522;type=read:status=DONE\033\\");
    HEAD("\033]5522;type=read:id=s;YSBi\007");
    CHECK(hvt_kitty_read_snapshot(value,id,HVT_KITTY_CLIPBOARD,small,1)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_kitty_read_snapshot(value,id,HVT_KITTY_CLIPBOARD,small,2)==HVT_OK);
    REPLIES("\033]5522;type=read:status=OK:id=s\033\\\033]5522;type=read:status=DATA:id=s:mime=YQ==;AA==\033\\\033]5522;type=read:status=DATA:id=s:mime=Yg==;/w==\033\\\033]5522;type=read:status=DONE:id=s\033\\");
    HEAD("\033]5522;type=read:id=d;YQ==\007");
    CHECK(hvt_kitty_read_status(value,id,HVT_KITTY_EIO)==HVT_INVALID_ARGUMENT);
    CHECK(hvt_kitty_read_status(value,id,HVT_KITTY_ENOSYS)==HVT_OK);
    REPLIES("\033]5522;type=read:status=ENOSYS:id=d\033\\");
    HEAD("\033]5522;type=read:id=d;YQ==\007");
    CHECK(hvt_kitty_decline(value,id)==HVT_OK);
    REPLIES("\033]5522;type=read:status=EPERM:id=d\033\\");

    /* A full queue refuses the exact opening step without consuming it. */
    for (size_t n=0;n<HVT_KITTY_STREAM_WINDOW/4;++n) CHECK(feed_all(value,"\033[5n")==HVT_OK);
    HEAD("\033]5522;type=read:id=p;YQ==\007");
    CHECK(hvt_observe(value,0,&before)==HVT_OK);
    CHECK(hvt_kitty_read_begin(value,id,HVT_KITTY_CLIPBOARD)==HVT_RESOURCE_LIMIT);
    CHECK(hvt_observe(value,0,&after)==HVT_OK && memcmp(&before,&after,sizeof before)==0);
    CHECK(hvt_request_head(value,&request)==HVT_OK && request.occurrence_id==id && !request.reply_required);
    CHECK(drain(value)==HVT_OK && hvt_kitty_read_status(value,id,HVT_KITTY_EBUSY)==HVT_OK);
    REPLIES("\033]5522;type=read:status=EBUSY:id=p\033\\");

    /* Keep the real queue exactly full across a mixed read. A one-byte
       shortage cannot move the cursor, retire the head or change revisions. */
    for (int reset=0;reset<2;++reset) {
        for (size_t n=0;n<HVT_KITTY_STREAM_WINDOW/4;++n) CHECK(feed_all(value,"\033[5n")==HVT_OK);
        HEAD("\033]5522;type=read:id=p/q:loc=primary;YSAuIGI=\007");
        CHECK(feed_all(value,"\033]5522;type=read:id=next;YQ==\007")==HVT_OK);
        const size_t full=HVT_KITTY_STREAM_WINDOW;
        CHECK(hvt_copy_replies(value,expected,full,&count)==HVT_OK && count==full);
#define RETRY_STEP(call,packet) do { \
        const size_t len=sizeof(packet)-1; \
        CHECK(hvt_consume_replies(value,len-1)==HVT_OK); \
        CHECK(hvt_observe(value,0,&before)==HVT_OK); \
        CHECK((call)==HVT_RESOURCE_LIMIT); \
        CHECK(hvt_observe(value,0,&after)==HVT_OK && memcmp(&before,&after,sizeof before)==0); \
        CHECK(hvt_consume_replies(value,1)==HVT_OK && (call)==HVT_OK); \
        memmove(expected,expected+len,full-len); memcpy(expected+full-len,packet,len); \
        CHECK(hvt_copy_replies(value,wire,full,&count)==HVT_OK && count==full && memcmp(wire,expected,full)==0); \
    } while (0)
        RETRY_STEP(hvt_kitty_read_begin(value,id,HVT_KITTY_PRIMARY),"\033]5522;type=read:status=OK:loc=primary:id=pq\033\\");
        RETRY_STEP(hvt_kitty_read_data(value,id,&a,1),"\033]5522;type=read:status=DATA:id=pq:mime=YQ==;AA==\033\\");
        CHECK(hvt_kitty_read_data(value,id,&b,1)==HVT_REQUEST_MISMATCH);
        RETRY_STEP(hvt_kitty_read_list(value,id,names,2,1),"\033]5522;type=read:status=DATA:id=pq:mime=Lg==;YSBiCg==\033\\");
        RETRY_STEP(hvt_kitty_read_data(value,id,&b,1),"\033]5522;type=read:status=DATA:id=pq:mime=Yg==;/w==\033\\");
        if (reset) {
            CHECK(hvt_kitty_read_status(value,id,HVT_KITTY_DONE)==HVT_RESOURCE_LIMIT);
            CHECK(hvt_consume_request(value,id)==HVT_REPLY_REQUIRED && hvt_reset(value)==HVT_OK);
            CHECK(hvt_copy_replies(value,wire,full,&count)==HVT_OK && count==full && memcmp(wire,expected,full)==0);
        } else {
            RETRY_STEP(hvt_kitty_read_status(value,id,HVT_KITTY_DONE),"\033]5522;type=read:status=DONE:id=pq\033\\");
        }
#undef RETRY_STEP
        CHECK(hvt_kitty_read_status(value,id,HVT_KITTY_DONE)==HVT_STALE_REQUEST);
        CHECK(hvt_request_head(value,&request)==HVT_OK && request.occurrence_id==id+1 && !request.reply_required);
        CHECK(drain(value)==HVT_OK && hvt_kitty_read_status(value,id+1,HVT_KITTY_EBUSY)==HVT_OK);
        REPLIES("\033]5522;type=read:status=EBUSY:id=next\033\\");
    }

    /* Write ownership and alias identity remain independent of acknowledgement. */
    HEAD("\033]5522;type=write:loc=primary:id=a/b+\007");
    CHECK(hvt_kitty_write_inspect(value,id,&location)==HVT_OK && location==HVT_KITTY_PRIMARY);
    CHECK(hvt_kitty_write_begin(value,id,HVT_KITTY_CLIPBOARD)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_kitty_write_begin(value,id,HVT_KITTY_PRIMARY)==HVT_OK);
    HEAD("\033]5522;type=walias:mime=YQ==;Yg==\007");
    CHECK(hvt_consume_request(value,id)==HVT_REPLY_REQUIRED && hvt_kitty_write_stage(value,id,&progress)==HVT_OK && progress==HVT_KITTY_STAGED);
    HEAD("\033]5522;type=wdata:mime=YQ==;AA\007");
    CHECK(hvt_kitty_write_stage(value,id,&progress)==HVT_OK && progress==HVT_KITTY_STAGED);
    HEAD("\033]5522;type=wdata:mime=YQ==;/w=\007");
    CHECK(hvt_kitty_write_abandon(value)==HVT_OK && hvt_kitty_write_stage(value,id,&progress)==HVT_OK && progress==HVT_KITTY_IGNORED);
    HEAD("\033]5522;type=write:loc=primary:id=a/b+\007");
    CHECK(hvt_kitty_write_begin(value,id,HVT_KITTY_PRIMARY)==HVT_OK);
    HEAD("\033]5522;type=walias:mime=YQ==;Yg==\007");
    CHECK(hvt_kitty_write_stage(value,id,&progress)==HVT_OK && progress==HVT_KITTY_STAGED);
    HEAD("\033]5522;type=wdata:loc=primary:mime=YQ==;AP\007");
    CHECK(hvt_kitty_write_stage(value,id,&progress)==HVT_OK && progress==HVT_KITTY_STAGED);
    HEAD("\033]5522;type=wdata:mime=YQ==;8=\007");
    CHECK(hvt_kitty_write_stage(value,id,&progress)==HVT_OK && progress==HVT_KITTY_STAGED);
    HEAD("\033]5522;type=wdata\007");
    CHECK(hvt_kitty_write_stage(value,id,&progress)==HVT_OK && progress==HVT_KITTY_READY);
    CHECK(hvt_kitty_write_prepared(value,id,&prepared)==HVT_OK && prepared.location==HVT_KITTY_PRIMARY && prepared.count==2 && prepared.unique_bytes==2);
    CHECK(hvt_kitty_write_ack(value,id,HVT_KITTY_DONE)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_kitty_write_take(0,value,id,&moved)==HVT_VERSION_MISMATCH && !moved);
    CHECK(hvt_kitty_write_take(HVT_NATIVE_VERSION,value,id,&moved)==HVT_OK && moved);
    CHECK(hvt_kitty_write_take(HVT_NATIVE_VERSION,value,id,&second)==HVT_REQUEST_MISMATCH && !second);
    CHECK(hvt_kitty_write_prepared(value,id,&prepared)==HVT_REQUEST_MISMATCH && !prepared.count);
    CHECK(hvt_kitty_write_info_read(moved,&owned)==HVT_OK && owned.count==2 && owned.unique_bytes==2 && owned.location==HVT_KITTY_PRIMARY);
    CHECK(hvt_kitty_write_entry(moved,0,&entry)==HVT_OK && hvt_kitty_write_entry(moved,1,&alias)==HVT_OK);
    CHECK(entry.mime.length==1 && alias.mime.length==1 && entry.mime.bytes[0]!=alias.mime.bytes[0]);
    CHECK(entry.data.length==2 && alias.data.length==2 && entry.data.bytes==alias.data.bytes && memcmp(entry.data.bytes,binary,2)==0);
    CHECK(hvt_kitty_write_entry(moved,2,&alias)==HVT_INVALID_ARGUMENT && !alias.data.length && !alias.data.bytes);
    CHECK(hvt_copy_replies(value,wire,sizeof wire,&count)==HVT_OK && !count);
    for (size_t n=0;n<HVT_KITTY_STREAM_WINDOW/4;++n) CHECK(feed_all(value,"\033[5n")==HVT_OK);
    CHECK(hvt_kitty_write_ack(value,id,HVT_KITTY_DONE)==HVT_RESOURCE_LIMIT && hvt_consume_request(value,id)==HVT_REPLY_REQUIRED);
    CHECK(drain(value)==HVT_OK && hvt_kitty_write_ack(value,id,HVT_KITTY_DONE)==HVT_OK);
    REPLIES("\033]5522;type=write:status=DONE:id=ab+\033\\");
    CHECK(hvt_reset_generation(value,&old_epoch)==HVT_OK);
    CHECK(hvt_reset(value)==HVT_OK && memcmp(entry.data.bytes,binary,2)==0);
    CHECK(hvt_reset_generation(value,&epoch)==HVT_OK && epoch!=old_epoch);
    HEAD("\033]5522;type=write:id=r\007");
    CHECK(hvt_kitty_write_reject(value,id,HVT_KITTY_DONE)==HVT_INVALID_ARGUMENT && hvt_kitty_write_reject(value,id,HVT_KITTY_EPERM)==HVT_OK);
    REPLIES("\033]5522;type=write:status=EPERM:id=r\033\\");
    HEAD("\033]5522;type=write:id=bad\007");
    CHECK(hvt_kitty_write_begin(value,id,HVT_KITTY_CLIPBOARD)==HVT_OK);
    HEAD("\033]5522;type=wdata:mime=YQ==;!\007");
    CHECK(hvt_kitty_write_stage(value,id,&progress)==HVT_OK && progress==HVT_KITTY_ABORTED);
    REPLIES("\033]5522;type=write:status=EINVAL:id=bad\033\\");
    HEAD("\033]5522;type=wdata\007");
    CHECK(hvt_kitty_write_stage(value,id,&progress)==HVT_OK && progress==HVT_KITTY_IGNORED);
    HEAD("\033]5522;type=write:id=abort\007");
    CHECK(hvt_kitty_write_begin(value,id,HVT_KITTY_CLIPBOARD)==HVT_OK);
    for (size_t n=0;n<HVT_KITTY_STREAM_WINDOW/4;++n) CHECK(feed_all(value,"\033[5n")==HVT_OK);
    CHECK(hvt_kitty_write_abort(value,HVT_KITTY_EPERM,&progress)==HVT_RESOURCE_LIMIT && !progress);
    CHECK(drain(value)==HVT_OK && hvt_kitty_write_abort(value,HVT_KITTY_EBUSY,&progress)==HVT_OK && progress==1);
    REPLIES("\033]5522;type=write:status=EPERM:id=abort\033\\");
    CHECK(hvt_kitty_write_abort(value,HVT_KITTY_EIO,&progress)==HVT_OK && !progress);

    /* Detached stream borrows only immutable payload bytes. Descriptor records
       may be retired immediately; the source terminal may then be destroyed. */
    memset(payload,255,sizeof payload);
    hvt_kitty_representation large[]={{{(const uint8_t *)"a",1},{payload,sizeof payload}},{{(const uint8_t *)"x",1},{NULL,0}},{{(const uint8_t *)"b",1},{binary,2}}};
    CHECK(feed_all(value,"\033[5n")==HVT_OK);
    HEAD("\033]5522;type=read:loc=primary:id=route;YSB4IGI=\007");
    CHECK(hvt_kitty_stream_open(0,value,id,HVT_KITTY_PRIMARY,large,3,&stream)==HVT_VERSION_MISMATCH && !stream);
    CHECK(hvt_kitty_stream_open(HVT_NATIVE_VERSION,value,id,HVT_KITTY_PRIMARY,large,3,&stream)==HVT_RESOURCE_LIMIT && !stream);
    CHECK(drain(value)==HVT_OK);
    CHECK(hvt_kitty_stream_open(HVT_NATIVE_VERSION,value,id,HVT_KITTY_CLIPBOARD,large,3,&stream)==HVT_REQUEST_MISMATCH && !stream);
    CHECK(hvt_kitty_stream_open(HVT_NATIVE_VERSION,value,id,HVT_KITTY_PRIMARY,large,3,&stream)==HVT_OK && stream);
    CHECK(hvt_request_head(value,&request)==HVT_OK && request.kind==HVT_REQUEST_NONE);
    memset(large,0,sizeof large);
    hvt_release(&value);
    CHECK(memcmp(entry.data.bytes,binary,2)==0);
    memset(wire,0xa5,sizeof wire);
    remaining=99; CHECK(hvt_kitty_stream_fill(stream,wire,HVT_KITTY_STREAM_WINDOW,NULL,&remaining)==HVT_INVALID_ARGUMENT && !remaining);
    CHECK(hvt_kitty_stream_fill(stream,wire,HVT_KITTY_STREAM_WINDOW-1,&count,&remaining)==HVT_BUFFER_TOO_SMALL && !count && !remaining && wire[0]==0xa5);
    CHECK(hvt_kitty_stream_fill(stream,payload,HVT_KITTY_STREAM_WINDOW,&count,&remaining)==HVT_INVALID_ARGUMENT && !count && !remaining && payload[0]==255);
#define APPEND_TEXT(text) do { const char *part=(text); const size_t n=strlen(part); CHECK(expected_len+n<=sizeof expected); memcpy(expected+expected_len,part,n); expected_len+=n; } while (0)
    APPEND_TEXT(opened);
    for (size_t n=0;n<16;++n) {
        APPEND_TEXT(prefix);
        CHECK(expected_len+5460<=sizeof expected);
        memset(expected+expected_len,'/',5460); expected_len+=5460;
        APPEND_TEXT("/w==\033\\");
    }
    APPEND_TEXT(prefix); APPEND_TEXT("/w==\033\\"); APPEND_TEXT(image); APPEND_TEXT(done);
    do {
        memset(wire,0xa5,sizeof wire);
        CHECK(hvt_kitty_stream_fill(stream,wire,HVT_KITTY_STREAM_WINDOW,&count,&remaining)==HVT_OK);
        CHECK(count && count<=HVT_KITTY_STREAM_WINDOW && count<=expected_len-offset);
        CHECK(memcmp(wire,expected+offset,count)==0 && wire[count]==0xa5);
        offset+=count; CHECK(remaining==expected_len-offset);
    } while (remaining);
    CHECK(offset==expected_len && offset>HVT_KITTY_STREAM_WINDOW);
    CHECK(hvt_kitty_stream_fill(stream,NULL,0,&count,&remaining)==HVT_OK && !count && !remaining);
    printf("VT C peer: typed OSC 5522 read/write, detached stream, alias lifetime, pressure and paste generation PASS\n");
cleanup:
    hvt_kitty_stream_release(&stream);
    hvt_kitty_stream_release(&stream);
    hvt_kitty_write_release(&moved);
    hvt_kitty_write_release(&moved);
    hvt_kitty_write_release(&second);
    hvt_release(&value);
#undef APPEND_TEXT
#undef REPLIES
#undef HEAD
    return failed;
}

int main(void) {
    if (program_status_proof()!=0 || functional_key_proof()!=0 || kitty_clipboard_proof()!=0) return 1;
    int failed=0;
    hvt_terminal *value=NULL,*fresh=NULL;
    hvt_observation *source=NULL,*peer=NULL;
    hvt_config config={2,8,4,0,8,16};
    hvt_state state={0},before={0},after={0};
    hvt_feed_progress progress={0},zero_progress={0};
    hvt_cell copied={0},cell={0};
    hvt_request request={0};
    hvt_search_match match={0};
    hvt_selection_range range={0};
    hvt_interaction interaction={0};
    hvt_animation animation={0};
    uint8_t bytes[HVT_INPUT_BUFFER_BYTES+1],uri[128]={0},selected[16]={0};
    size_t count=0;
    const char expected_uri[]="https://example.invalid/vt";
    CHECK(hvt_cpp_proof()==0 && hvt_abi_version()==HVT_NATIVE_VERSION);
    CHECK(graphics_proof()==0);
    CHECK(graphics_reply_pressure_proof()==0);
    CHECK(output_proof()==0);
    CHECK(hvt_create(0,&config,&value)==HVT_VERSION_MISMATCH && !value);
    CHECK(hvt_create(HVT_NATIVE_VERSION,NULL,&value)==HVT_INVALID_ARGUMENT && !value);
    CHECK(hvt_create(HVT_NATIVE_VERSION,&config,NULL)==HVT_INVALID_ARGUMENT);
    config.reserved=1;
    CHECK(hvt_create(HVT_NATIVE_VERSION,&config,&value)==HVT_INVALID_ARGUMENT && !value);
    config.reserved=0; config.cell_width=0;
    CHECK(hvt_create(HVT_NATIVE_VERSION,&config,&value)==HVT_INVALID_ARGUMENT && !value);
    config.cell_width=8; config.rows=65535; config.columns=65535;
    CHECK(hvt_create(HVT_NATIVE_VERSION,&config,&value)==HVT_RESOURCE_LIMIT && !value);
    config.rows=2; config.columns=8;
    CHECK(hvt_create(HVT_NATIVE_VERSION,&config,&value)==HVT_OK && value);
    CHECK(hvt_observation_open(0,value,&source)==HVT_VERSION_MISMATCH && !source);
    CHECK(hvt_observation_open(HVT_NATIVE_VERSION,NULL,&source)==HVT_INVALID_ARGUMENT && !source);
    CHECK(hvt_observation_open(HVT_NATIVE_VERSION,value,NULL)==HVT_INVALID_ARGUMENT);
    CHECK(hvt_observe(value,0,&before)==HVT_OK);
    CHECK(hvt_observation_open(HVT_NATIVE_VERSION,value,&source)==HVT_OK && source);
    CHECK(hvt_observation_open(HVT_NATIVE_VERSION,value,&peer)==HVT_OK && peer==source);
    CHECK(hvt_observation_open(HVT_NATIVE_VERSION,value,&source)==HVT_INVALID_ARGUMENT && source==peer);
    CHECK(hvt_observe(value,0,&after)==HVT_OK && memcmp(&before,&after,sizeof before)==0);
    hvt_terminal *saved=value;
    CHECK(hvt_create(HVT_NATIVE_VERSION,&config,&value)==HVT_INVALID_ARGUMENT && value==saved);
    config.rows=0; /* Constructor does not borrow config. */
    CHECK(hvt_observe(value,0,&state)==HVT_OK && state.rows==2 && state.columns==8 && state.cell_width==8 && !state.reserved);
    memset(&progress,0xa5,sizeof progress);
    CHECK(hvt_feed(value,NULL,1,17,&progress)==HVT_INVALID_ARGUMENT && memcmp(&progress,&zero_progress,sizeof progress)==0);
    CHECK(hvt_feed(value,(const uint8_t *)"X",SIZE_MAX,17,&progress)==HVT_RESOURCE_LIMIT);
    CHECK(hvt_feed(value,(const uint8_t *)(uintptr_t)(UINTPTR_MAX-1),4,17,&progress)==HVT_INVALID_ARGUMENT);
    CHECK(hvt_feed(value,NULL,0,17,&progress)==HVT_OK && !progress.consumed);
    CHECK(feed_all(value,"e\xcc")==HVT_OK);
    CHECK(feed_all(value,"\x81\xe7\x95\x8c")==HVT_OK);
    CHECK(hvt_copy_cell(value,0,0,0,&copied)==HVT_OK && copied.scalar_count==2 && copied.scalars[0]=='e' && copied.scalars[1]==0x301);
    CHECK(hvt_copy_cell(value,0,0,2,&cell)==HVT_OK && cell.width==2 && cell.x==1 && cell.scalars[0]==0x754c);
    CHECK(feed_all(value,"\rX")==HVT_OK && copied.scalars[0]=='e');
    CHECK(hvt_resize(value,4,16,10,20)==HVT_OK);
    CHECK(hvt_observe(value,0,&before)==HVT_OK);
    CHECK(hvt_resize(value,4,16,0,20)==HVT_INVALID_ARGUMENT);
    CHECK(hvt_observe(value,0,&after)==HVT_OK && memcmp(&before,&after,sizeof before)==0);
    CHECK(feed_all(value,"\033[?2048h")==HVT_OK && drain(value)==HVT_OK);
    CHECK(hvt_resize(value,4,16,0,0)==HVT_OK);
    CHECK(hvt_observe(value,0,&state)==HVT_OK && state.cell_width==10 && state.cell_height==20);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && count==strlen("\033[48;4;16;80;160t") && memcmp(bytes,"\033[48;4;16;80;160t",count)==0);
    CHECK(drain(value)==HVT_OK && feed_all(value,"\033[?2048l")==HVT_OK);
    CHECK(feed_all(value,"\033[?2033$p\033[?998n\033[?2033h\033[?2033h\033[?2033l\033[?2033$p")==HVT_OK);
    const char visibility[]="\033[?2033;2$y\033[?999;1n\033[?999;1n\033[?999;1n\033[?2033;2$y";
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && count==sizeof visibility-1 && memcmp(bytes,visibility,count)==0);
    CHECK(drain(value)==HVT_OK);
    CHECK(feed_all(value,"\033[H\033[2Jalpha e\xcc\x81 \xe7\x95\x8c\r\n\033]8;;https://example.invalid/vt\007\xe7\x95\x8c\033]8;;\007\r\n\033[8msecret\033[0m public")==HVT_OK);
    CHECK(hvt_search(value,(const uint8_t *)"alpha",5,0,0,0,0,&match)==HVT_OK && match.found && match.start_column==0 && match.end_column==4);
    CHECK(hvt_expand_selection(value,HVT_SELECTION_WORD,0,match.row,1,16,0,&range)==HVT_OK && range.found && range.end_column==4);
    memset(selected,0xa5,sizeof selected);
    CHECK(hvt_copy_selection(value,range.start_row,range.start_column,range.end_row,range.end_column,16,0,selected,1,&count)==HVT_BUFFER_TOO_SMALL && !count && selected[0]==0xa5);
    CHECK(hvt_copy_selection(value,range.start_row,range.start_column,range.end_row,range.end_column,16,0,selected,sizeof selected,&count)==HVT_OK && count==5 && memcmp(selected,"alpha",5)==0 && selected[5]==0xa5);
    CHECK(hvt_search(value,(const uint8_t *)"secret",6,0,0,0,0,&match)==HVT_OK && !match.found);
    CHECK(hvt_search(value,(const uint8_t *)"e\xcc\x81",3,1,0,0,0,&match)==HVT_OK && match.found && match.start_column==6);
    CHECK(hvt_search(value,(const uint8_t *)"x",HVT_MAX_SEARCH_QUERY_BYTES+1u,0,0,0,0,&match)==HVT_RESOURCE_LIMIT && !match.found);
    CHECK(hvt_search(value,(const uint8_t *)"x",1,2,0,0,0,&match)==HVT_INVALID_ARGUMENT);
    hvt_row_shape rows[5]; memset(rows,0xa5,sizeof rows);
    CHECK(hvt_copy_row_shapes(value,0,rows,1,&count)==HVT_BUFFER_TOO_SMALL && count==4 && rows[0].wrapped==0xa5);
    CHECK(hvt_copy_row_shapes(value,0,rows,SIZE_MAX,&count)==HVT_OK && count==4 && rows[4].wrapped==0xa5);
    CHECK(hvt_copy_row_shapes(value,0,(hvt_row_shape *)(uintptr_t)(UINTPTR_MAX-1),SIZE_MAX,&count)==HVT_INVALID_ARGUMENT);
    memset(uri,0xa5,sizeof uri);
    CHECK(hvt_copy_hyperlink(value,0,1,1,16,0,uri,1,&count)==HVT_BUFFER_TOO_SMALL && uri[0]==0xa5 && count==sizeof expected_uri-1);
    CHECK(hvt_copy_hyperlink(value,0,1,1,16,0,uri,sizeof uri,&count)==HVT_OK && memcmp(uri,expected_uri,count)==0 && uri[count]==0xa5);
    CHECK(hvt_copy_hyperlink(value,0,0,0,16,0,NULL,0,&count)==HVT_OK && count==0);
    CHECK(hvt_copy_hyperlink(value,0,1,1,15,0,bytes,sizeof bytes,&count)==HVT_CONTEXT_CHANGED && !count);
    CHECK(feed_all(value,"\033[?1h\033[?1000h\033[?1006h\033[?1004h\033[?1007h\033[?2004h")==HVT_OK);
    CHECK(hvt_get_interaction(value,&interaction)==HVT_OK && interaction.flags==3 && !interaction._reserved);
    memset(bytes,0xa5,sizeof bytes); count=99;
    CHECK(hvt_encode_named_key(value,HVT_KEY_UP,HVT_PRESS,0,bytes,HVT_INPUT_BUFFER_BYTES-1,&count)==HVT_BUFFER_TOO_SMALL && count==0 && bytes[0]==0xa5);
    CHECK(hvt_encode_named_key(value,HVT_KEY_UP,HVT_PRESS,0,bytes,SIZE_MAX,&count)==HVT_OK && count==3 && memcmp(bytes,"\033OA",3)==0 && bytes[HVT_INPUT_BUFFER_BYTES]==0xa5);
    CHECK(hvt_encode_named_key(value,0,HVT_PRESS,0,bytes,sizeof bytes,&count)==HVT_INVALID_ARGUMENT && !count);
    CHECK(hvt_encode_unicode_key(value,0xd800,HVT_PRESS,0,bytes,sizeof bytes,&count)==HVT_INVALID_ARGUMENT && !count);
    CHECK(hvt_encode_unicode_key(value,0x3bb,HVT_PRESS,0,bytes,sizeof bytes,&count)==HVT_OK && count==2 && memcmp(bytes,"\xce\xbb",2)==0);
    CHECK(hvt_encode_focus(value,HVT_FOCUS_IN,bytes,sizeof bytes,&count)==HVT_OK && count==3 && memcmp(bytes,"\033[I",3)==0);
    CHECK(hvt_encode_mouse(value,HVT_MOUSE_PRESS,HVT_BUTTON_LEFT,0,0xff,0,0,0,0,0,bytes,sizeof bytes,&count)==HVT_INVALID_ARGUMENT && !count);
    CHECK(hvt_encode_mouse(value,HVT_MOUSE_PRESS,HVT_BUTTON_LEFT,0,1,0,0,2,0,0,bytes,sizeof bytes,&count)==HVT_INVALID_ARGUMENT && !count);
    CHECK(hvt_encode_mouse(value,HVT_MOUSE_PRESS,HVT_BUTTON_LEFT,0,1,0,0,0,UINT32_MAX,UINT32_MAX,bytes,sizeof bytes,&count)==HVT_OK && count==strlen("\033[<0;1;1M") && memcmp(bytes,"\033[<0;1;1M",count)==0);
    CHECK(hvt_encode_paste(value,(const uint8_t *)"p",1,bytes,sizeof bytes,&count)==HVT_OK && count==13 && memcmp(bytes,"\033[200~p\033[201~",13)==0);
    CHECK(hvt_encode_paste(value,(const uint8_t *)"p",SIZE_MAX,bytes,sizeof bytes,&count)==HVT_RESOURCE_LIMIT && !count);
    CHECK(hvt_encode_paste(value,(const uint8_t *)(uintptr_t)(UINTPTR_MAX-1),4,bytes,sizeof bytes,&count)==HVT_INVALID_ARGUMENT && !count);
    CHECK(hvt_encode_paste(value,(const uint8_t *)"p",1,(uint8_t *)(uintptr_t)(UINTPTR_MAX-2),SIZE_MAX,&count)==HVT_INVALID_ARGUMENT && !count);
    CHECK(hvt_encode_named_key(value,HVT_KEY_UP,HVT_PRESS,0,(uint8_t *)(uintptr_t)(UINTPTR_MAX-2),SIZE_MAX,&count)==HVT_INVALID_ARGUMENT && !count);
    CHECK(feed_all(value,"\033[?2004l")==HVT_OK);
    memcpy(bytes+20,"abc",3);
    CHECK(hvt_encode_paste(value,bytes+20,3,bytes,SIZE_MAX,&count)==HVT_OK && count==3 && memcmp(bytes,"abc",3)==0);
    uint8_t alias_before[sizeof bytes]; memcpy(alias_before,bytes,sizeof bytes);
    CHECK(hvt_encode_paste(value,bytes,3,bytes,sizeof bytes,&count)==HVT_INVALID_ARGUMENT && !count && memcmp(alias_before,bytes,sizeof bytes)==0);
    memcpy(bytes+15,"xyz",3);
    CHECK(hvt_encode_paste(value,bytes+15,3,bytes,15,&count)==HVT_OK && count==3 && memcmp(bytes,"xyz",3)==0);
    CHECK(hvt_encode_paste(value,NULL,0,bytes,sizeof bytes,&count)==HVT_OK && !count);
    CHECK(drain(value)==HVT_OK);
    CHECK(feed_all(value,"\033[?1000l\033[1;1'z")==HVT_OK);
    CHECK(hvt_encode_mouse(value,HVT_MOUSE_MOVE,HVT_BUTTON_NONE,0,0,0,0,1,0,0,bytes,sizeof bytes,&count)==HVT_OK && !count);
    CHECK(feed_all(value,"\033[1;1;1;1'w")==HVT_OK);
    CHECK(hvt_observe(value,0,&before)==HVT_OK);
    CHECK(hvt_encode_mouse(value,HVT_MOUSE_PRESS,HVT_BUTTON_LEFT,0,1,2,3,1,UINT32_MAX,UINT32_MAX,bytes,HVT_INPUT_BUFFER_BYTES-1,&count)==HVT_BUFFER_TOO_SMALL && !count);
    CHECK(hvt_observe(value,0,&after)==HVT_OK && memcmp(&before,&after,sizeof before)==0);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && !count);
    CHECK(hvt_encode_mouse(value,HVT_MOUSE_PRESS,HVT_BUTTON_LEFT,0,1,2,3,1,UINT32_MAX,UINT32_MAX,bytes,sizeof bytes,&count)==HVT_OK && !count);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && count==strlen("\033[10;4;4294967296;4294967296;1&w") && memcmp(bytes,"\033[10;4;4294967296;4294967296;1&w",count)==0);
    CHECK(drain(value)==HVT_OK);
    CHECK(hvt_encode_mouse(value,HVT_MOUSE_MOVE,HVT_BUTTON_NONE,0,0,0,0,1,0,0,bytes,sizeof bytes,&count)==HVT_OK && !count);
    CHECK(feed_all(value,"\033[1;1;1;1'w")==HVT_OK);
    CHECK(hvt_encode_mouse(value,HVT_MOUSE_PRESS,HVT_BUTTON_LEFT,0,1,2,3,1,UINT32_MAX-1,UINT32_MAX-1,bytes,sizeof bytes,&count)==HVT_OK && !count);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && count==strlen("\033[10;4;4294967295;4294967295;1&w") && memcmp(bytes,"\033[10;4;4294967295;4294967295;1&w",count)==0);
    CHECK(drain(value)==HVT_OK && feed_all(value,"\033[0'z")==HVT_OK);
    CHECK(feed_all(value,"A\033[5nTAIL")==HVT_OK);
    CHECK(hvt_copy_replies(value,NULL,0,&count)==HVT_BUFFER_TOO_SMALL && count==4);
    memset(bytes,0xa5,sizeof bytes);
    CHECK(hvt_copy_replies(value,bytes,1,&count)==HVT_BUFFER_TOO_SMALL && count==4 && bytes[0]==0xa5);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && count==4 && memcmp(bytes,"\033[0n",4)==0);
    CHECK(hvt_observe(value,0,&before)==HVT_OK);
    CHECK(hvt_consume_replies(value,0)==HVT_OK);
    CHECK(hvt_observe(value,0,&after)==HVT_OK && memcmp(&before,&after,sizeof before)==0);
    CHECK(hvt_consume_replies(value,SIZE_MAX)==HVT_INVALID_ARGUMENT);
    CHECK(hvt_consume_replies(value,1)==HVT_OK);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && count==3 && memcmp(bytes,"[0n",3)==0);
    CHECK(hvt_consume_replies(value,3)==HVT_OK);
    CHECK(feed_all(value,"\033]52;c;?\007")==HVT_OK);
    CHECK(hvt_request_head(value,&request)==HVT_OK && request.kind==HVT_REQUEST_CLIPBOARD && request.reply_required);
    const uint64_t clipboard_id=request.occurrence_id;
    CHECK(hvt_copy_request_payload(value,clipboard_id,NULL,0,&count)==HVT_BUFFER_TOO_SMALL && count==3);
    memset(bytes,0xa5,sizeof bytes);
    CHECK(hvt_copy_request_payload(value,clipboard_id+1,bytes,sizeof bytes,&count)==HVT_STALE_REQUEST && !count && bytes[0]==0xa5);
    CHECK(hvt_copy_request_payload(value,clipboard_id,bytes,sizeof bytes,&count)==HVT_OK && count==3 && memcmp(bytes,"c;?",3)==0);
    CHECK(hvt_consume_request(value,clipboard_id)==HVT_REPLY_REQUIRED);
    CHECK(hvt_reply_clipboard(value,clipboard_id,(const uint8_t *)"x",HVT_MAX_INPUT_BYTES+1u)==HVT_RESOURCE_LIMIT);
    CHECK(hvt_observe(value,0,&before)==HVT_OK);
    CHECK(hvt_reply_pointer_shape(value,clipboard_id,(const uint8_t *)"default",7)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_reply_color_preference(value,clipboard_id,HVT_COLOR_DARK)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_reply_container_state(value,clipboard_id,HVT_CONTAINER_STATE_NORMAL)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_reply_container_position(value,clipboard_id,1,2)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_reply_container_screen_cells(value,clipboard_id,24,80)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_reply_container_icon_title(value,clipboard_id,(const uint8_t *)"native",6)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_decline_container(value,clipboard_id)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_reply_color_preference(value,clipboard_id+1,HVT_COLOR_DARK)==HVT_STALE_REQUEST);
    CHECK(hvt_observe(value,0,&after)==HVT_OK && memcmp(&before,&after,sizeof before)==0);
    CHECK(hvt_request_head(value,&request)==HVT_OK && request.occurrence_id==clipboard_id && request.kind==HVT_REQUEST_CLIPBOARD);
    CHECK(hvt_copy_request_payload(value,clipboard_id,bytes,sizeof bytes,&count)==HVT_OK && count==3 && memcmp(bytes,"c;?",3)==0);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && !count);
    CHECK(hvt_reply_clipboard(value,clipboard_id,NULL,0)==HVT_OK);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && count==9 && memcmp(bytes,"\033]52;c;\033\\",9)==0);
    CHECK(drain(value)==HVT_OK);
    /* The standalone host exposes the packet but has no MIME paste consumer. */
    CHECK(feed_all(value,"\033[?5522h\033[?5522$p\033[?5522l")==HVT_OK);
    const char unsupported[]="\033[?5522;0$y";
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && count==sizeof unsupported-1 && memcmp(bytes,unsupported,count)==0);
    CHECK(drain(value)==HVT_OK);
    CHECK(feed_all(value,"\033]5522;type=read:loc=primary:id=m;Lg==\007")==HVT_OK);
    CHECK(hvt_request_head(value,&request)==HVT_OK && request.kind==HVT_REQUEST_CLIPBOARD && !request.reply_required);
    CHECK(request.data.clipboard.protocol==HVT_CLIPBOARD_KITTY_5522 && request.data.clipboard.operation==HVT_CLIPBOARD_PACKET);
    CHECK(request.data.clipboard.selection_len==0);
    const uint64_t mime_id=request.occurrence_id;
    const char packet[]="type=read:loc=primary:id=m;Lg==";
    CHECK(hvt_reply_clipboard(value,mime_id,NULL,0)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_copy_request_payload(value,mime_id,bytes,sizeof bytes,&count)==HVT_OK && count==sizeof packet-1 && memcmp(bytes,packet,count)==0);
    CHECK(hvt_consume_request(value,mime_id)==HVT_OK);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && !count);
    CHECK(feed_all(value,"\033]52;c;QQ==\007")==HVT_OK);
    CHECK(hvt_request_head(value,&request)==HVT_OK);
    CHECK(hvt_reply_clipboard(value,request.occurrence_id,NULL,0)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_consume_request(value,request.occurrence_id)==HVT_OK);
    CHECK(feed_all(value,"\033]22;?default\007")==HVT_OK);
    CHECK(hvt_request_head(value,&request)==HVT_OK && request.kind==HVT_REQUEST_POINTER_SHAPE && request.data.pointer_shape.query_requested && !request.reply_required);
    CHECK(hvt_consume_request(value,request.occurrence_id)==HVT_OK);
    CHECK(feed_all(value,"\033]22;?default\007")==HVT_OK);
    CHECK(hvt_request_head(value,&request)==HVT_OK);
    CHECK(hvt_reply_pointer_shape(value,request.occurrence_id,(const uint8_t *)"default",7)==HVT_OK);
    CHECK(drain(value)==HVT_OK);
    CHECK(feed_all(value,"\033[?996n")==HVT_OK);
    CHECK(hvt_request_head(value,&request)==HVT_OK && request.kind==HVT_REQUEST_COLOR_PREFERENCE);
    CHECK(hvt_reply_color_preference(value,request.occurrence_id,0)==HVT_INVALID_ARGUMENT);
    CHECK(hvt_reply_color_preference(value,request.occurrence_id,HVT_COLOR_DARK)==HVT_OK);
    CHECK(drain(value)==HVT_OK);
    CHECK(feed_all(value,"\033[11t")==HVT_OK && hvt_request_head(value,&request)==HVT_OK);
    CHECK(hvt_reply_container_state(value,request.occurrence_id,0)==HVT_INVALID_ARGUMENT);
    CHECK(hvt_reply_container_state(value,request.occurrence_id,HVT_CONTAINER_STATE_NORMAL)==HVT_OK);
    CHECK(drain(value)==HVT_OK);
    CHECK(feed_all(value,"\033[13t")==HVT_OK && hvt_request_head(value,&request)==HVT_OK);
    CHECK(hvt_reply_container_state(value,request.occurrence_id,HVT_CONTAINER_STATE_NORMAL)==HVT_REQUEST_MISMATCH);
    CHECK(hvt_reply_container_position(value,request.occurrence_id,1,2)==HVT_OK);
    CHECK(drain(value)==HVT_OK);
    CHECK(feed_all(value,"\033[19t")==HVT_OK && hvt_request_head(value,&request)==HVT_OK);
    CHECK(hvt_reply_container_screen_cells(value,request.occurrence_id,24,80)==HVT_OK);
    CHECK(drain(value)==HVT_OK);
    CHECK(feed_all(value,"\033[20t")==HVT_OK && hvt_request_head(value,&request)==HVT_OK);
    CHECK(hvt_reply_container_icon_title(value,request.occurrence_id,(const uint8_t *)"native",6)==HVT_OK);
    CHECK(drain(value)==HVT_OK);
    CHECK(feed_all(value,"\033[11t")==HVT_OK && hvt_request_head(value,&request)==HVT_OK);
    CHECK(hvt_decline_container(value,request.occurrence_id)==HVT_OK);
    CHECK(feed_all(value,"\r\nh0\r\nh1\r\nh2\r\nh3\r\nh4\r\nh5")==HVT_OK);
    CHECK(hvt_observe(value,0,&state)==HVT_OK && state.history_count);
    CHECK(feed_all(value,"\033[?2004h\033[?1049hALT\033[5n\033]52;c;?\007")==HVT_OK);
    CHECK(hvt_request_head(value,&request)==HVT_OK && request.kind==HVT_REQUEST_CLIPBOARD);
    const uint64_t reset_id=request.occurrence_id;
    CHECK(hvt_observe(value,0,&before)==HVT_OK && before.alternate_screen);
    CHECK(hvt_reset(value)==HVT_OK);
    CHECK(hvt_observe(value,0,&after)==HVT_OK && !after.alternate_screen && after.terminal_revision==before.terminal_revision+1 && after.content_revision==before.content_revision+1);
    CHECK(!after.history_count && after.history_row_base==state.history_row_base+state.history_count && after.cell_width==10 && after.cell_height==20);
    CHECK(hvt_request_head(value,&request)==HVT_OK && request.occurrence_id==reset_id);
    CHECK(hvt_copy_replies(value,bytes,sizeof bytes,&count)==HVT_OK && count==4);
    CHECK(hvt_reply_clipboard(value,reset_id,NULL,0)==HVT_OK && drain(value)==HVT_OK);
    CHECK(hvt_service_animations(value,1000000,&animation)==HVT_OK && !animation.changed && !animation.deadline_present && !animation.next_ms && !animation.reserved[0] && !animation.reserved[1]);
    unsigned filled=0;
    for (;filled<1024;++filled) {
        memset(&progress,0xa5,sizeof progress);
        const uint32_t result=hvt_feed(value,(const uint8_t *)"\007",1,100,&progress);
        if (result==HVT_RESOURCE_LIMIT) { CHECK(memcmp(&progress,&zero_progress,sizeof progress)==0); break; }
        CHECK(result==HVT_OK && progress.consumed==1);
    }
    CHECK(filled>0 && filled<1024 && hvt_observe(value,0,&before)==HVT_OK);
    memset(&progress,0xa5,sizeof progress);
    CHECK(hvt_feed(value,(const uint8_t *)"Z\007",2,101,&progress)==HVT_RESOURCE_LIMIT && memcmp(&progress,&zero_progress,sizeof progress)==0);
    CHECK(hvt_observe(value,0,&after)==HVT_OK && after.terminal_revision>before.terminal_revision);
    CHECK(hvt_copy_cell(value,0,0,0,&cell)==HVT_OK && cell.scalars[0]=='Z');
    /* Explicit reset also retires a fragmented control, not queued bells. */
    CHECK(feed_all(value,"\033[31")==HVT_OK);
    CHECK(hvt_reset(value)==HVT_OK);
    config=(hvt_config){2,8,0,0,0,0};
    CHECK(hvt_create(HVT_NATIVE_VERSION,&config,&fresh)==HVT_OK);
    CHECK(hvt_request_head(fresh,&request)==HVT_OK && request.kind==HVT_REQUEST_NONE);
    CHECK(hvt_observe(fresh,0,&state)==HVT_OK && !state.cell_width && !state.cell_height);
    hvt_release(&fresh);
    for (unsigned n=0;n<filled;++n) {
        CHECK(hvt_request_head(value,&request)==HVT_OK && request.kind==HVT_REQUEST_BELL);
        CHECK(hvt_consume_request(value,request.occurrence_id)==HVT_OK);
    }
    CHECK(feed_all(value,"R")==HVT_OK);
    CHECK(hvt_copy_cell(value,0,0,0,&cell)==HVT_OK && cell.scalars[0]=='R');
    hvt_release(&value);
    CHECK(!value && copied.scalars[0]=='e' && copied.scalars[1]==0x301 && memcmp(selected,"alpha",5)==0 && memcmp(uri,expected_uri,sizeof expected_uri-1)==0);
cleanup:
    hvt_release(&fresh);
    hvt_release(&value);
    hvt_release(&value);
    hvt_release(NULL);
    if (hvt_observation_release(&source)!=HVT_OK || source ||
        hvt_observation_release(&peer)!=HVT_OK || peer ||
        hvt_observation_release(&source)!=HVT_OK || hvt_observation_release(NULL)!=HVT_OK) failed=1;
    if (!failed) puts("VT C peer: standalone owner, Unicode/input/query/request/reply/reset, hostile admission and lifetime PASS");
    return failed ? 1 : 0;
}

_Static_assert(sizeof(hvt_image)==24 && _Alignof(hvt_image)==8,"hvt_image layout");
_Static_assert(offsetof(hvt_image,generation)==0,"hvt_image.generation");
_Static_assert(offsetof(hvt_image,image_id)==8,"hvt_image.image_id");
_Static_assert(offsetof(hvt_image,width)==12,"hvt_image.width");
_Static_assert(offsetof(hvt_image,height)==16,"hvt_image.height");
_Static_assert(offsetof(hvt_image,byte_count)==20,"hvt_image.byte_count");
_Static_assert(sizeof(hvt_image_placement)==56 && _Alignof(hvt_image_placement)==8,"hvt_image_placement layout");
_Static_assert(offsetof(hvt_image_placement,generation)==0,"hvt_image_placement.generation");
_Static_assert(offsetof(hvt_image_placement,image_id)==8,"hvt_image_placement.image_id");
_Static_assert(offsetof(hvt_image_placement,source_x)==12,"hvt_image_placement.source_x");
_Static_assert(offsetof(hvt_image_placement,source_y)==16,"hvt_image_placement.source_y");
_Static_assert(offsetof(hvt_image_placement,source_width)==20,"hvt_image_placement.source_width");
_Static_assert(offsetof(hvt_image_placement,source_height)==24,"hvt_image_placement.source_height");
_Static_assert(offsetof(hvt_image_placement,cell_x)==28,"hvt_image_placement.cell_x");
_Static_assert(offsetof(hvt_image_placement,cell_y)==32,"hvt_image_placement.cell_y");
_Static_assert(offsetof(hvt_image_placement,pixel_width)==36,"hvt_image_placement.pixel_width");
_Static_assert(offsetof(hvt_image_placement,pixel_height)==40,"hvt_image_placement.pixel_height");
_Static_assert(offsetof(hvt_image_placement,z)==44,"hvt_image_placement.z");
_Static_assert(offsetof(hvt_image_placement,row)==48,"hvt_image_placement.row");
_Static_assert(offsetof(hvt_image_placement,column)==50,"hvt_image_placement.column");
_Static_assert(offsetof(hvt_image_placement,reserved)==52,"hvt_image_placement.reserved");
_Static_assert(sizeof(hvt_graphics)==56 && _Alignof(hvt_graphics)==8,"hvt_graphics layout");
_Static_assert(offsetof(hvt_graphics,terminal_revision)==0,"hvt_graphics.terminal_revision");
_Static_assert(offsetof(hvt_graphics,graphics_revision)==8,"hvt_graphics.graphics_revision");
_Static_assert(offsetof(hvt_graphics,content_revision)==16,"hvt_graphics.content_revision");
_Static_assert(offsetof(hvt_graphics,image_count)==24,"hvt_graphics.image_count");
_Static_assert(offsetof(hvt_graphics,placement_count)==28,"hvt_graphics.placement_count");
_Static_assert(offsetof(hvt_graphics,history_offset)==32,"hvt_graphics.history_offset");
_Static_assert(offsetof(hvt_graphics,cell_width)==36,"hvt_graphics.cell_width");
_Static_assert(offsetof(hvt_graphics,cell_height)==40,"hvt_graphics.cell_height");
_Static_assert(offsetof(hvt_graphics,rows)==44,"hvt_graphics.rows");
_Static_assert(offsetof(hvt_graphics,columns)==46,"hvt_graphics.columns");
_Static_assert(offsetof(hvt_graphics,alternate_screen)==48,"hvt_graphics.alternate_screen");
_Static_assert(offsetof(hvt_graphics,reserved)==49,"hvt_graphics.reserved");
_Static_assert(HVT_MAX_IMAGES==256,"HVT_MAX_IMAGES");
_Static_assert(HVT_MAX_IMAGE_PLACEMENTS==16384,"HVT_MAX_IMAGE_PLACEMENTS");
_Static_assert(HVT_MAX_IMAGE_DIMENSION==4096,"HVT_MAX_IMAGE_DIMENSION");
_Static_assert(HVT_MAX_IMAGE_BYTES==16777216,"HVT_MAX_IMAGE_BYTES");
_Static_assert(HVT_MAX_IMAGE_STORAGE_BYTES==67108864,"HVT_MAX_IMAGE_STORAGE_BYTES");

_Static_assert(HVT_REQUEST_PROGRAM_STATUS==13,"program status additive request kind");
_Static_assert(HVT_PROGRAM_STATUS_REPORT==1 && HVT_PROGRAM_STATUS_CLEAR==2 &&
    HVT_PROGRAM_STATUS_PROCESS_EXITED==3 && HVT_PROGRAM_STATUS_PROMPT_STARTED==4,"native action tags");
_Static_assert(sizeof(hvt_request_program_status)==32 &&
    _Alignof(hvt_request_program_status)==8,"native status descriptor layout");
_Static_assert(offsetof(hvt_request_program_status,reset_generation)==0 &&
    offsetof(hvt_request_program_status,id_offset)==8 &&
    offsetof(hvt_request_program_status,msg_len)==18 &&
    offsetof(hvt_request_program_status,app_offset)==20 &&
    offsetof(hvt_request_program_status,action)==24 &&
    offsetof(hvt_request_program_status,reserved)==29,"native status field offsets");
_Static_assert(sizeof(hvt_request_data)==32 && sizeof(hvt_request)==56 &&
    offsetof(hvt_request,data)==24,"previous v2 request layouts remain binary identical");

_Static_assert(sizeof(hvt_output_loss)==24 && _Alignof(hvt_output_loss)==8,"hvt_output_loss layout");
_Static_assert(offsetof(hvt_output_loss,id)==0,"hvt_output_loss.id");
_Static_assert(offsetof(hvt_output_loss,byte_count)==8,"hvt_output_loss.byte_count");
_Static_assert(offsetof(hvt_output_loss,reason)==16,"hvt_output_loss.reason");
_Static_assert(offsetof(hvt_output_loss,reserved)==17,"hvt_output_loss.reserved");
_Static_assert(sizeof(hvt_output_view)==96 && _Alignof(hvt_output_view)==8,"hvt_output_view layout");
_Static_assert(offsetof(hvt_output_view,text)==0,"hvt_output_view.text");
_Static_assert(offsetof(hvt_output_view,text_len)==8,"hvt_output_view.text_len");
_Static_assert(offsetof(hvt_output_view,open_line)==16,"hvt_output_view.open_line");
_Static_assert(offsetof(hvt_output_view,open_line_len)==24,"hvt_output_view.open_line_len");
_Static_assert(offsetof(hvt_output_view,losses)==32,"hvt_output_view.losses");
_Static_assert(offsetof(hvt_output_view,loss_count)==40,"hvt_output_view.loss_count");
_Static_assert(offsetof(hvt_output_view,terminal_revision)==48,"hvt_output_view.terminal_revision");
_Static_assert(offsetof(hvt_output_view,oldest)==56,"hvt_output_view.oldest");
_Static_assert(offsetof(hvt_output_view,cursor)==64,"hvt_output_view.cursor");
_Static_assert(offsetof(hvt_output_view,newest)==72,"hvt_output_view.newest");
_Static_assert(offsetof(hvt_output_view,reported_id)==80,"hvt_output_view.reported_id");
_Static_assert(offsetof(hvt_output_view,line_count)==88,"hvt_output_view.line_count");
_Static_assert(offsetof(hvt_output_view,kind)==90,"hvt_output_view.kind");
_Static_assert(offsetof(hvt_output_view,more)==91,"hvt_output_view.more");
_Static_assert(offsetof(hvt_output_view,open_line_omitted)==92,"hvt_output_view.open_line_omitted");
_Static_assert(offsetof(hvt_output_view,reserved)==93,"hvt_output_view.reserved");
_Static_assert(HVT_OUTPUT_DATA==1,"HVT_OUTPUT_DATA");
_Static_assert(HVT_OUTPUT_CURSOR_STALE==2,"HVT_OUTPUT_CURSOR_STALE");
_Static_assert(HVT_OUTPUT_CURSOR_AHEAD==3,"HVT_OUTPUT_CURSOR_AHEAD");
_Static_assert(HVT_OUTPUT_LINE_TOO_LONG==4,"HVT_OUTPUT_LINE_TOO_LONG");
_Static_assert(HVT_OUTPUT_OPEN_LINE_TOO_LONG==5,"HVT_OUTPUT_OPEN_LINE_TOO_LONG");
_Static_assert(HVT_OUTPUT_LOSS_LINE_TOO_LONG==1,"HVT_OUTPUT_LOSS_LINE_TOO_LONG");
