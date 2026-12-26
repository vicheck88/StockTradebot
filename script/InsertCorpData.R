print(paste0(Sys.time()," : Starting Script"))

library(RPostgres)
library(DBI)
library(jsonlite)

config=read_json("~/config.json")
dbConfig=config$database

conn<-dbConnect(RPostgres::Postgres(),dbname=dbConfig$database,host=dbConfig$host,port=dbConfig$port,user=dbConfig$user,password=dbConfig$passwd)
#함수 불러돌이기
scriptDir <- dirname(normalizePath(sub("^--file=","",grep("^--file=",commandArgs(),value=TRUE)[1])))
source(file.path(scriptDir,"RQuantFunctionList.R"),encoding="utf-8")
source(file.path(scriptDir,"telegramAPI.R"),encoding="utf-8")
source(file.path(scriptDir,"PublicCorp.R"),encoding="utf-8")

#전월 말 날짜 구하기
print(paste0(Sys.time()," : Starting to get date"))

availableDate<-getLastBizdayofMonth(2)
if(month(Sys.Date())==month(availableDate[2])) {
  availableDate<-availableDate[1]
} else{
  availableDate<-availableDate[2]
}
print(paste0("Date: ",availableDate))

prevCorpTable <- as.data.table(dbGetQuery(conn,SQL(
  "SELECT * FROM metainfo.월별기업정보 WHERE 일자=(SELECT max(일자) FROM metainfo.월별기업정보)")))
if (!nrow(prevCorpTable)) stop("No previous monthly snapshot")
latestDate <- max(prevCorpTable$일자)
corpTable <- NULL
corpList <- unique(prevCorpTable$종목코드)
if (as.Date(availableDate)>latestDate) {
  day <- format(as.Date(availableDate),"%Y%m%d")
  for (attempt in 1:3) {
    corpTable <- tryCatch(publicCorp(day,config,prevCorpTable),error=function(e) {
      message(Sys.time()," [",attempt,"/3] Corporate data: ",conditionMessage(e))
      NULL
    })
    if (!is.null(corpTable)) break
    if (attempt<3) Sys.sleep(60)
  }
  if (is.null(corpTable)) {
    sendMessage(paste("Monthly data unavailable for",day,"- retry next run. Using previous list."))
  } else {
    corpList <- union(corpList,corpTable$종목코드)
    message(Sys.time()," Succeed in getting corp Data. ",nrow(corpTable))
  }
} else message("Monthly snapshot already stored: ",latestDate)

dbDisconnect(conn)
conn<-dbConnect(RPostgres::Postgres(),dbname=dbConfig$database,host=dbConfig$host,port=dbConfig$port,user=dbConfig$user,password=dbConfig$passwd)

print(paste0(Sys.time()," : Starting to write FS (total: ",length(corpList)," corps)"))
successCount<-0; failCount<-0
for(code in corpList){
  tryCatch({
    if(!dbIsValid(conn)) stop("Database connection is not valid",call.=FALSE)

    # 연결재무 (ReportGB=D)
    htmlData<-getFSHtmlFromFnGuide(code, reportGB='D')
    fsQ<-cleanFSHtmlToDataFrame('Q',htmlData[code])
    fsY<-cleanFSHtmlToDataFrame('Y',htmlData[code])
    if(!is.null(fsQ)) fsQ[, 연결구분 := '연결']
    if(!is.null(fsY)) fsY[, 연결구분 := '연결']

    # 별도재무 (ReportGB=B)
    htmlData_sep<-getFSHtmlFromFnGuide(code, reportGB='B')
    fsQ_sep<-cleanFSHtmlToDataFrame('Q',htmlData_sep[code])
    fsY_sep<-cleanFSHtmlToDataFrame('Y',htmlData_sep[code])
    if(!is.null(fsQ_sep)){
      fsQ_sep[, 연결구분 := '별도']
      fsQ<-rbind(fsQ, fsQ_sep)
    }
    if(!is.null(fsY_sep)){
      fsY_sep[, 연결구분 := '별도']
      fsY<-rbind(fsY, fsY_sep)
    }

    FfsY<-data.table(dbGetQuery(conn,SQL(sprintf("SELECT * from metainfo.연간재무제표 WHERE 종목코드='%s'",code))))
    FfsQ<-data.table(dbGetQuery(conn,SQL(sprintf("SELECT * from metainfo.분기재무제표 WHERE 종목코드='%s'",code))))

    names(fsQ)<-names(FfsQ[,-'등록일자'])
    names(fsY)<-names(FfsY[,-'등록일자'])
    newfsQ<-fsetdiff(fsQ,FfsQ[,-'등록일자'])
    newfsY<-fsetdiff(fsY,FfsY[,-'등록일자'])
    newfsQ$등록일자<-Sys.Date()
    newfsY$등록일자<-Sys.Date()
    setcolorder(newfsQ, names(FfsQ))
    setcolorder(newfsY, names(FfsY))
    dbWriteTable(conn,SQL("metainfo.분기재무제표"),newfsQ,append=TRUE,row.names=FALSE)
    dbWriteTable(conn,SQL("metainfo.연간재무제표"),newfsY,append=TRUE,row.names=FALSE)
    successCount<<-successCount+1
    print(paste0(Sys.time()," : [",which(corpList==code),"/",length(corpList),"] ", "Success: ",code," Q:",nrow(newfsQ)," Y:",nrow(newfsY)))
  },error=function(e){
    if(isFatalDatabaseError(e,conn)){
      fatalText<-paste0(
        Sys.time()," : FATAL: Database connection failed while processing ",
        code," | ",conditionMessage(e)
      )
      print(fatalText)
      try(sendMessage(fatalText,0),silent=TRUE)
      stop(fatalText,call.=FALSE)
    }
    failCount<<-failCount+1
    print(paste0(Sys.time()," : [",which(corpList==code),"/",length(corpList),"] ", "FAIL: ",code," | ",conditionMessage(e)))
  })
}

text<-paste0(Sys.time()," : Complete updating FS (Success:",successCount," Fail:",failCount,")")
print(text)
print(paste0("telegram message send: ",sendMessage(text,0)))

#현재 날짜가 기록된 날짜보다 늦을 경우
if(!is.null(corpTable)){
    print(paste0(Sys.time()," : Starting to summarize financial data"))
    fs<-NULL
    for(i in 1:nrow(corpTable)){
      oldN<-NROW(fs)
      code<-corpTable[i,종목코드]
      fsY<-data.table(dbGetQuery(conn,SQL(sprintf("SELECT * from metainfo.연간재무제표 WHERE 종목코드='%s' AND 연결구분='연결'",code))))
      fsQ<-data.table(dbGetQuery(conn,SQL(sprintf("SELECT * from metainfo.분기재무제표 WHERE 종목코드='%s' AND 연결구분='연결'",code))))
      fsY_sep<-data.table(dbGetQuery(conn,SQL(sprintf("SELECT * from metainfo.연간재무제표 WHERE 종목코드='%s' AND 연결구분='별도'",code))))
      fsQ_sep<-data.table(dbGetQuery(conn,SQL(sprintf("SELECT * from metainfo.분기재무제표 WHERE 종목코드='%s' AND 연결구분='별도'",code))))
      fsY<-unique(fsY,by=names(fsY)[1:4])
      fsQ<-unique(fsQ,by=names(fsQ)[1:4])
      fsY_sep<-unique(fsY_sep,by=names(fsY_sep)[1:4])
      fsQ_sep<-unique(fsQ_sep,by=names(fsQ_sep)[1:4])
      res<-cleanDataAndExtractEntitiesFromFS(corpTable[i,],fsY,fsQ,TRUE,fsY_sep,fsQ_sep)
      if(!is.null(fs) & !is.null(res)) names(res)<-names(fs)
      fs<-rbind(fs,res)
      if(oldN<NROW(fs)) print(paste0(Sys.time()," : [",i,"/",nrow(corpTable),"] success: Summarizing Data of ",corpTable[i,]$종목코드))
    }
    
    dbDisconnect(conn)
    conn<-dbConnect(RPostgres::Postgres(),dbname=dbConfig$database,host=dbConfig$host,port=dbConfig$port,user=dbConfig$user,password=dbConfig$passwd)
    
    res<-dbWriteTable(conn,SQL("metainfo.월별기업정보"),fs,append=TRUE)
    print(paste0(Sys.time()," : Finished"))
    sendMessage("Finished to summarize financial data")
} else{ print(paste0(Sys.time()," : No new monthly snapshot written. Script finished"))}
