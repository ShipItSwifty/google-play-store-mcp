import MCP

enum PlayDashboard {
    static let uri = "ui://google-play/overview.html"

    static func resource() throws -> UIResource {
        try UIResource(
            uri: uri, name: "play-overview", html: html, title: "Google Play overview",
            ui: UIResourceMetadata(csp: [], prefersBorder: true))
    }

    static let html = #"""
        <!doctype html>
        <html lang="en">
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Google Play overview</title>
        <style>
        :root{color-scheme:light dark;font:15px/1.5 system-ui}
        body{margin:16px;overflow-wrap:anywhere}
        h1{font-size:18px;margin:0 0 12px}
        details{border-top:1px solid #8886;padding:12px 0}
        summary{cursor:pointer;font-weight:600}
        p{margin:6px 0;font-variant-numeric:tabular-nums}
        progress{accent-color:#26976c;display:block;width:100%}
        </style>
        <main aria-live="polite"><h1>Waiting for Google Play data…</h1></main>
        <script>
        const main=document.querySelector('main')
        function add(parent,tag,text){
          const node=document.createElement(tag)
          node.textContent=text
          parent.append(node)
          return node
        }
        const percent=new Intl.NumberFormat(undefined,{style:'percent',maximumFractionDigits:3})
        function render(data){
          main.replaceChildren()
          add(main,'h1',data.packageName)
          if(Array.isArray(data.tracks)){
            if(!data.tracks.length)add(main,'p','No tracks found')
            for(const track of data.tracks){
              const panel=add(main,'details','')
              panel.open=true
              add(panel,'summary',track.track)
              if(!track.releases?.length)add(panel,'p','No releases')
              for(const release of track.releases??[]){
                const versions=(release.versionCodes??[]).join(', ')
                const fraction=release.status==='completed'?1:release.userFraction
                add(panel,'p',[release.name,versions,release.status].filter(Boolean).join(' · '))
                if(Number.isFinite(fraction)){
                  const label=percent.format(fraction)+' rollout'
                  const bar=add(panel,'progress',label)
                  bar.value=fraction
                  bar.setAttribute('aria-label',label)
                  add(panel,'p',label)
                }
              }
            }
          }else{
            for(const [key,title] of [['crashRate','Crash rate'],['anrRate','ANR rate']]){
              const series=data[key]
              const panel=add(main,'details','')
              add(panel,'summary',title+' · '+series.startDate+' – '+series.endDate)
              const points=series.groups[0]?.daily??[]
              if(!points.length)add(panel,'p','No daily data')
              for(const point of points){
                const rate=point.metrics[key]
                add(panel,'p',point.date+' · '+(Number.isFinite(rate)?percent.format(rate):'Unavailable'))
              }
            }
          }
        }
        function send(message){parent.postMessage({jsonrpc:'2.0',...message},'*')}
        window.addEventListener('message',event=>{
          if(event.source!==parent||event.data?.jsonrpc!=='2.0')return
          const {id,result,method,params}=event.data
          if(id===1&&result)send({method:'ui/notifications/initialized',params:{}})
          if(method==='ui/notifications/tool-result'){
            if(params?.structuredContent)render(params.structuredContent)
            else main.textContent='Overview unavailable. See the tool response.'
          }
        })
        send({id:1,method:'ui/initialize',params:{
          protocolVersion:'2026-01-26',appInfo:{name:'Google Play overview',version:'1.0.0'},appCapabilities:{}
        }})
        </script>
        </html>
        """#
}
