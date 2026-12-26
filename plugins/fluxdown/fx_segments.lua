-- 每个分段按文件内的真实字节位置绘制。内部统一使用左闭右开区间。
local M={}
local min,max,floor,ceil=math.min,math.max,math.floor,math.ceil

function M.add(row,start,last,downloaded)
  if row.total<=0 or start<0 or last<start or start>=row.total then return end
  local stop=min(row.total,last+1) -- FluxDown 的 end_byte 包含末字节
  local part={lo=start,hi=stop,edge=min(stop,start+max(0,downloaded))}
  row.parts=row.parts or {}
  row.parts[#row.parts+1]=part
end

function M.finish(row)
  local parts=row.parts
  if not parts then return end
  table.sort(parts,function(a,b) return a.lo<b.lo or (a.lo==b.lo and a.hi<b.hi) end)
  local frontier,covered,complete,extent=0,0,true,0
  for _,part in ipairs(parts) do
    if part.lo~=extent then complete=false end
    extent=max(extent,part.hi)
    -- 文件动态拆段时，不要把相互覆盖的字节重复计入已下载量。
    covered=covered+max(0,part.edge-max(part.lo,frontier))
    frontier=max(frontier,part.edge)
  end
  if covered==0 and row.done>0 then row.parts=nil;return end
  if complete and extent==row.total and #parts>1 then row.done=covered
  else row.done=max(row.done,covered) end
end

-- 索引只有分段进度，只标记近期确实写入过数据的分段，不推测连接数。
function M.mark_motion(row,old,ms)
  if row.status~=1 or not row.parts or not old or old.status~=1 or not old.parts
      or row.epoch~=old.epoch or row.total~=old.total then return end
  local by_start={}
  for _,p in ipairs(old.parts) do by_start[p.lo]=p end
  for _,p in ipairs(row.parts) do
    local prev=by_start[p.lo]
    if prev and p.edge<p.hi and p.edge>=prev.edge then
      p.moved=p.edge>prev.edge and ms or prev.moved
      if p.moved and ms-p.moved<2500 then p.moving=true end
    end
  end
end

function M.changed(a,b)
  if a==b then return false end
  if not a or not b or #a~=#b then return true end
  for i,x in ipairs(a) do
    local y=b[i]
    if x.lo~=y.lo or x.hi~=y.hi or x.edge~=y.edge or x.moving~=y.moving then return true end
  end
  return false
end

-- 把各段在每一列中实际覆盖的宽度加起来，极小的分段共用一列。
-- 返回值为各列的已完成占比、近期写入区域和分隔线，均按零起点坐标索引。
function M.project(row,width)
  local filled,active,split={},{},{}
  local scale=width/row.total
  local frontier=0
  for _,p in ipairs(row.parts) do
    local start,edge,stop=p.lo*scale,p.edge*scale,p.hi*scale
    local left=max(start,frontier)
    if edge>left then
      for x=floor(left),min(width,ceil(edge))-1 do
        local coverage=min(edge,x+1)-max(left,x)
        filled[x]=min(1,(filled[x] or 0)+coverage)
      end
    end
    frontier=max(frontier,edge)
    if p.moving then
      for x=floor(edge),min(width,ceil(stop))-1 do active[x]=true end
    end
    if stop-start>=5 and p.hi<row.total then split[floor(stop)]=true end
  end
  return filled,active,split
end

function M.bar(ui,row,width,height,seed,track)
  local filled,active,split=M.project(row,width)
  local ink=ui.color.adaptive(seed,{usage="series"})
  return ui.canvas(width,height,function(g)
    local radius=height/2
    g:rect(0,0,width,height,{color=track,corner=radius})
    -- 合并连续满列，末列按实际覆盖宽度绘制；多走一列收尾。
    local left,marker
    for x=0,width do
      local v=not split[x] and filled[x] or 0
      if v>0 then left=left or x end
      if left and v<1 then
        local right=x+v
        if left==0 or right==width then
          g:clip(left,0,right-left,height,function(clip)
            clip:rect(0,0,width,height,{color=ink,corner=radius})
          end)
        else
          g:rect(left,0,right-left,height,{color=ink})
        end
        left=nil
      end
      -- 主题可强制 series 不透明，活动段尚未下载的部分只画居中细线。
      if active[x] and not split[x] and v<1 then
        marker=marker or x+v
      elseif marker then
        g:rect(marker,radius-1,x-marker,2,{color=ink,corner=1})
        marker=nil
      end
    end
  end,{key="bar:"..row.id,transition="none",frame={w="fill",h=height}})
end
return M
