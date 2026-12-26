# Public stock prices, KIS stock master and optional OpenDART annual dividends.
# Never log request URLs: they contain the service key.
corpGet <- function(url, query=list()) {
  r <- tryCatch(httr::GET(url, query=query, httr::timeout(45)),
                error=function(e) stop("Corporate data connection failed", call.=FALSE))
  if (r$status_code != 200L) stop("Corporate data HTTP ", r$status_code)
  r$content
}

publicPage <- function(path, key, day, page=1L, ...) {
  raw <- corpGet(paste0("https://apis.data.go.kr/1160100/",path),
                 list(serviceKey=key,basDt=day,pageNo=page,numOfRows=1000L,resultType="json",...))
  x <- tryCatch(jsonlite::fromJSON(rawToChar(raw))$response,
                error=function(e) stop("Invalid public API response"))
  if (!identical(x$header$resultCode,"00")) stop("Public API rejected ",path)
  x$body
}

publicPrices <- function(day,key) {
  if (!is.character(key) || !nzchar(key)) stop("Missing public API key")
  path <- "GetStockSecuritiesInfoService_V3/getStockPriceInfo_V3"
  parts <- list()
  n <- 0L
  repeat {
    b <- publicPage(path,key,day,length(parts)+1L)
    if (!length(parts)) total <- as.integer(b$totalCount)
    if (!total) stop("Prices not published for ",day)
    a <- b$items$item
    if (!is.data.frame(a) || !nrow(a) || as.integer(b$totalCount)!=total ||
        !all(a$basDt==day)) stop("Inconsistent stock price page")
    parts[[length(parts)+1L]] <- a
    n <- n+nrow(a)
    if (n>=total) break
  }
  a <- data.table::rbindlist(parts)
  if (n!=total || anyDuplicated(a$srtnCd) || !all(grepl("^[A-Z0-9]{6}$",a$srtnCd)))
    stop("Incomplete or duplicate stock codes")
  a <- a[mrktCtg %in% c("KOSPI","KOSDAQ") & !grepl("스팩|기업인수목적",itmsNm) & endsWith(srtnCd,"0")]
  x <- a[,.(일자=as.Date(day,"%Y%m%d"),종목코드=srtnCd,종목명=itmsNm,시장구분=mrktCtg,
           산업분류=NA_character_,`현재가(종가)`=as.numeric(clpr),시가총액=as.numeric(mrktTotAmt))]
  if (anyNA(x[,c(1:4,6:7),with=FALSE]) || !all(c("KOSPI","KOSDAQ") %in% x$시장구분))
    stop("Missing stock data")
  x
}

corpZip <- function(raw, entry) {
  f <- tempfile(fileext=".zip")
  on.exit(unlink(f))
  writeBin(raw,f)
  info <- utils::unzip(f,list=TRUE)
  i <- match(tolower(entry),tolower(info$Name))
  if (is.na(i)) stop("Unexpected archive format")
  con <- unz(f,info$Name[i],"rb")
  on.exit(close(con),add=TRUE)
  readBin(con,"raw",info$Length[i])
}

# KIS stocks_info/kis_{kospi,kosdaq}_code_mst.py: byte offsets excluding newline.
kisMaster <- function(market) {
  file <- paste0(market,"_code.mst")
  raw <- corpZip(corpGet(paste0("https://new.real.download.dws.co.kr/common/master/",file,".zip")),file)
  rows <- strsplit(rawToChar(raw),"\n",fixed=TRUE,useBytes=TRUE)[[1]]
  size <- if (market=="kospi") 288L else 282L
  if (!length(rows) || !all(nchar(rows,type="bytes") %in% c(size,size+1L))) stop("KIS row size changed")
  bytes <- lapply(rows,charToRaw)
  field <- function(i) vapply(bytes,function(b) rawToChar(b[i]),character(1))
  flag <- field(if (market=="kospi") 124L else 119L)
  if (!all(flag %in% c("Y","N")) || !any(flag=="Y")) stop("KIS management field changed")
  data.table::data.table(code=trimws(field(1:9)),sector=field(65:72),flag=flag,spac=field(if(market=='kospi') 91L else 86L))
}

corpIndustry <- function(name,day,key) {
  b <- publicPage("service/GetCorpBasicInfoService_V2/getCorpOutline_V2",key,day,corpNm=name)
  a <- b$items$item
  if (!is.data.frame(a) || as.integer(b$totalCount)>nrow(a)) return(NA_character_)
  v <- unique(trimws(a$sicNm[which(trimws(a$enpPbanCmpyNm)==name)]))
  v <- v[!is.na(v) & nzchar(v)]
  if(length(v)==1L) v else NA_character_
}

dartDps <- function(key,corp,year) {
  raw <- corpGet("https://opendart.fss.or.kr/api/alotMatter.json",
                 list(crtfc_key=key,corp_code=corp,bsns_year=year,reprt_code="11011"))
  ans <- jsonlite::fromJSON(rawToChar(raw))
  if (identical(ans$status,"013")) return(NULL)
  if (!identical(ans$status,"000")) stop("DART status ",ans$status)
  a <- ans$list
  sel <- grepl("주당현금배당금",gsub("[[:space:]]","",a$se))
  if (!any(sel)) return(NA_real_)
  if ("stock_knd" %in% names(a)) {
    kind <- trimws(a$stock_knd)
    if (any(sel & grepl("보통",kind))) sel <- sel & grepl("보통",kind)
    else if (!all(is.na(kind[sel]) | kind[sel] %in% c("","-"))) return(NA_real_)
  }
  v <- unique(gsub(",","",trimws(a$thstrm[which(sel)])))
  if (length(v)>1L) v <- setdiff(v,c("-","",NA_character_))
  if (identical(v,"-") && any(grepl("현금배당금총액",gsub("[[:space:]]","",a$se)) & a$thstrm %in% c("-","0"))) return(0)
  if(length(v)!=1L || !grepl("^[0-9]+([.][0-9]+)?$",v)) return(NA_real_)
  as.numeric(v)
}

publicCorp <- function(day,config,previous) {
  key <- config$stock_price_token
  x <- publicPrices(day,key)
  if(nrow(x)<0.95*nrow(previous) || anyDuplicated(previous$종목코드)) stop("Check stock universe")
  m <- rbind(kisMaster("kospi"),kisMaster("kosdaq"))
  if(anyDuplicated(m$code)) stop("Duplicate KIS codes")
  k <- match(x$종목코드,m$code)
  x <- x[which(is.na(k) | m$spac[k]!="Y")]
  k <- match(x$종목코드,m$code)
  old <- match(x$종목코드,previous$종목코드)
  if(mean(is.na(k))>0.02) stop("KIS coverage too low")
  x[,산업분류:=as.character(previous$산업분류[old])]
  sector <- paste(x$시장구분,m$sector[k])
  known <- !is.na(k) & !is.na(x$산업분류) & m$sector[k]!="00000000"
  # Only infer missing labels when all existing peers agree.
  labels <- split(x$산업분류[known],sector[known])
  labels <- vapply(labels,function(v) if(length(v)>=3L && length(unique(v))==1L) v[1] else NA_character_,character(1))
  missing <- which(is.na(x$산업분류))
  x$산업분류[missing] <- labels[sector[missing]]
  for(i in which(is.na(x$산업분류))) {
    x$산업분류[i] <- tryCatch(corpIndustry(x$종목명[i],day,key),error=function(e) NA_character_)
  }
  dps <- rep(NA_real_,nrow(x))
  dart <- config$dart$api_key
  fresh <- 0L
  if (!is.character(dart) || length(dart)!=1L || nchar(dart)!=40L) stop("Missing OpenDART key")
  doc <- xml2::read_xml(corpZip(corpGet("https://opendart.fss.or.kr/api/corpCode.xml",
                              list(crtfc_key=dart)),"CORPCODE.xml"))
  nodes <- xml2::xml_find_all(doc,"//list[normalize-space(stock_code)!='']")
  codes <- xml2::xml_text(xml2::xml_find_first(nodes,"stock_code"),trim=TRUE)
  ids <- xml2::xml_text(xml2::xml_find_first(nodes,"corp_code"))[match(x$종목코드,codes)]
  year <- as.integer(substr(day,1,4))-1L
  failures <- 0L
  for(i in which(!is.na(ids))) {
    Sys.sleep(0.15)
    value <- tryCatch({
      v <- dartDps(dart,ids[i],year)
      if (is.null(v) && substr(day,5,6)<="03") v <- dartDps(dart,ids[i],year-1L)
      v
    },error=function(e) {
      failures <<- failures+1L
      if (failures>=5L) stop("Repeated DART errors")
      message("DART request failed for ",x$종목코드[i])
      NA_real_
    })
    if(!is.null(value) && !is.na(value)) {dps[i] <- value; fresh <- fresh+1L}
  }

  if (fresh < nrow(x)*0.7) stop("Insufficient DART coverage")
  price <- x[["현재가(종가)"]]
  x[,주당배당금:=dps]
  x[,배당수익률:=ifelse(price>0,round(100*dps/price,2),NA_real_)]
  x[,관리여부:=ifelse(m$flag[k]=="Y","관리종목","-")]
  message(sprintf("stocks=%d missing industry=%d unknown management=%d DART=%d missing DPS=%d",
                  nrow(x),sum(is.na(x$산업분류)),sum(is.na(x$관리여부)),fresh,sum(is.na(dps))))
  data.table::setorder(x,시가총액)
  x
}
