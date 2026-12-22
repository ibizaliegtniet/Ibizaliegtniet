// A plain link: no LinkedIn widget, tracking pixel or remote image.
export const LINKEDIN_URL='https://nl.linkedin.com/in/ed-beemsterboer';
export function withLinkedIn(message){
 const label='Volg Ed Beemsterboer op LinkedIn';
 const result={...message,text:String(message.text||'')+'\n\n'+label+': '+LINKEDIN_URL};
 if(typeof message.html==='string')result.html=message.html.replace(/<\/body>/i,'<p style="text-align:center;font:14px Arial,sans-serif;padding:12px 20px"><a style="color:#203a2e;text-decoration:underline" href="'+LINKEDIN_URL+'">'+label+'</a></p></body>');
 return result;
}
