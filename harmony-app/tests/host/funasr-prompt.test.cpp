// Compile this standalone with c++ -std=c++17. Exercises the production prompt
// driver with a deterministic batch sink; no weights or Harmony SDK required.
#include "../../entry/src/main/cpp/funasr_engine.cpp"
#include <cassert>
int main() {
    using namespace offline_ai;
    for (size_t len : {511u,512u,513u}) {
        std::vector<int> prefix(len,42), cached;
        int32_t position=-1;
        std::string error;
        std::vector<size_t> spans;
        size_t cursor=0;
        int logits=0;
        auto write=[&](PromptStage stage,size_t offset,size_t n,int32_t pos,bool output) {
            assert(n<=512 && size_t(pos)==cursor);
            if (stage==PromptStage::Prefix) { assert(offset==cursor);spans.push_back(n); }
            if (output) { assert(stage==PromptStage::Suffix); ++logits; }
            cursor+=n;
            return true;
        };
        const size_t ctx=len+100+1+kMaxNewTokens; // fits exactly
        assert(prefill_prompt(prefix,100,1,ctx,512,true,cached,position,error,
                              [](int){return false;}, [](){},write));
        assert(cached==prefix && position==int(len+101) && logits==1);
        if(len>512) assert((spans==std::vector<size_t>{512,1}));
        else assert((spans==std::vector<size_t>{len}));
        int clear=0;
        assert(!prefill_prompt(prefix,100,1,ctx-1,512,true,cached,position,error,
                               [](int){return true;},[&](){++clear;},write));
        assert(clear==1 && cached.empty() && position==0 && error.find("热词过长")==0);
    }
    // Native can have consumed a prefix chunk before reporting an error. On the
    // next utterance no metadata or KV from the failed prefill may be reused.
    std::vector<int> prefix(513,42), cache={1,2,3};
    std::string error;
    int32_t pos=0; int kvRows=3, clears=0, prefixChunks=0;
    auto clear=[&](){kvRows=0; ++clears;};
    auto keep=[&](int length){kvRows=length;return true;};
    auto failSecond=[&](PromptStage stage,size_t,size_t n,int32_t,bool) {
        kvRows+=int(n);
        if (stage==PromptStage::Prefix && ++prefixChunks==2) return false;
        return true;
    };
    assert(!prefill_prompt(prefix,1,1,1024,512,true,cache,pos,error,keep,clear,failSecond));
    assert(kvRows==0 && clears==2 && cache.empty() && pos==0);
    prefixChunks=0;
    auto succeed=[&](PromptStage k,size_t,size_t n,int32_t cursor,bool) {
        assert(kvRows==cursor); kvRows+=int(n);
        if(k==PromptStage::Prefix) ++prefixChunks;
        return true;
    };
    assert(prefill_prompt(prefix,1,1,1024,512,true,cache,pos,error,keep,clear,succeed));
    assert(prefixChunks==2 && cache==prefix);
    prefixChunks=0;
    assert(prefill_prompt(prefix,1,1,1024,512,true,cache,pos,error,keep,clear,succeed));
    assert(prefixChunks==0 && kvRows==515 && pos==515);
}
