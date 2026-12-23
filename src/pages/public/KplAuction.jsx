import { useEffect } from "react";
import { supabase } from "../../lib/supabaseClient";
import auctionHtml from "../../assets/kpl-auction.html?raw";

function KplAuction() {
  useEffect(() => {
    window.kplAuctionSupabase = supabase;
    window.dispatchEvent(new Event("kpl-auction-supabase-ready"));
    return () => {
      window.kplAuctionCleanup?.();
      delete window.kplAuctionCleanup;
      delete window.kplAuctionSupabase;
    };
  }, []);

  return (
    <main aria-label="KPL Season 4 live player auction" className="kpl-auction-screen">
      <iframe
        title="KPL Season 4 live player auction"
        srcDoc={auctionHtml}
        loading="eager"
        className="kpl-auction-frame"
      />
      <style>{`
        html:has(.kpl-auction-screen), body:has(.kpl-auction-screen), #root:has(.kpl-auction-screen) { width:100%; min-height:100%; height:auto; margin:0; overflow-x:hidden; overflow-y:auto; }
        .kpl-auction-screen { width:100%; min-height:100dvh; height:auto; background:#050308; overflow:visible; }
        .kpl-auction-frame { display:block; width:100%; height:100vh; min-height:100vh; border:0; background:#050308; overflow:auto; }
      `}</style>
    </main>
  );
}

export default KplAuction;
